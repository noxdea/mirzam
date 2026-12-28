# frozen_string_literal: true

require "date"
require "digest"
require "fileutils"
require "json"
require "optparse"
require "pathname"
require "yaml"
require "zlib"
require "zaniah"
require_relative "mirzam/version"

module Mirzam
  class Error < StandardError; end
  Source = Data.define(:title, :author, :date, :tags, :description, :accent, :template, :logo, :avatar, :background) do
    def initialize(background: nil, **values) = super

    def self.from(hash)
      raise Error, "metadata must be a mapping" unless hash.is_a?(Hash)
      values = hash.transform_keys { |key| key.to_s.to_sym }
      ogp = values[:ogp].is_a?(Hash) ? values[:ogp].transform_keys { |key| key.to_s.to_sym } : {}
      title = text(values[:title]).to_s.strip
      raise Error, "front matter requires title" if title.empty?
      new(title: title, author: text(values[:author]),
        date: text(values[:date]), tags: Array(values[:tags]).map { |tag| text(tag) },
        description: text(values[:description]), accent: text(values[:accent] || ogp[:accent]),
        template: text(values[:template] || ogp[:template])&.to_sym,
        logo: text(values[:logo] || ogp[:logo]), avatar: text(values[:avatar] || ogp[:avatar]),
        background: text(values[:background] || ogp[:background]))
    end

    # Numbers and dates convert to US-ASCII strings, which Zaniah refuses to lay out.
    def self.text(value) = value&.to_s&.encode(Encoding::UTF_8)
    private_class_method :text
  end

  module FrontMatter
    module_function

    def parse(text)
      text = text.to_s.delete_prefix("\uFEFF")
      raise Error, "input must be UTF-8" unless text.encoding == Encoding::UTF_8 && text.valid_encoding?
      return Source.from(title: heading(text) || text) unless text.start_with?("---")
      closing = text.match(/^---\s*$\n?/, 3)
      raise Error, "front matter is not closed" unless closing
      header = text[4...closing.begin(0)]
      values = YAML.safe_load(header, permitted_classes: [Date, Time], aliases: false) || {}
      raise Error, "front matter must be a mapping" unless values.is_a?(Hash)
      title = heading(text[closing.end(0)..]) unless values.key?("title")
      Source.from(title ? values.merge("title" => title) : values)
    rescue Psych::Exception => error
      raise Error, "invalid front matter: #{error.message}" unless error.is_a?(Psych::SyntaxError)
      # The header starts on the second line of the file.
      raise Error, "invalid front matter at line #{error.line + 1}: #{[error.problem, error.context].compact.join(" ")}"
    end

    def read(path)
      parse(File.read(path, encoding: "UTF-8"))
    rescue Errno::ENOENT
      raise Error, "input file not found: #{path}"
    end

    def heading(body) = body[/^\#{1,6}[ \t]+(.+?)[ \t]*#*[ \t]*\r?$/, 1]
    private_class_method :heading
  end

  module Input
    module_function

    def read(path)
      source = File.read(path, encoding: "UTF-8").delete_prefix("\uFEFF")
      metadata = File.extname(path).downcase == ".json" ? Source.from(JSON.parse(source)) : FrontMatter.parse(source)
      base = File.dirname(File.expand_path(path))
      metadata.with(logo: resolve_asset(metadata.logo, base), avatar: resolve_asset(metadata.avatar, base),
        background: resolve_asset(metadata.background, base))
    rescue Errno::ENOENT
      raise Error, "input file not found: #{path}"
    rescue JSON::ParserError => error
      raise Error, "invalid JSON: #{error.message}"
    end

    def resolve_asset(value, base)
      return value unless value && !value.empty? && !Pathname.new(value).absolute?
      File.expand_path(value, base)
    rescue ArgumentError
      value
    end
    private_class_method :resolve_asset
  end

  module Sizing
    SIZES = [64, 56, 48, 42, 36, 28, 20].freeze
    module_function

    def fit_size(text, max_width:, max_height:, typesetter: nil)
      return SIZES.last unless typesetter
      SIZES.find do |size|
        paragraph = typesetter.layout_paragraph(text.to_s, width: max_width, size: size,
          wrap: :word, kinsoku: :hanging)
        paragraph.height <= max_height
      end || SIZES.last
    end
  end

  # Pictures scaled to the pixels they cover. Zaniah draws the nearest pixel, which leaves
  # photos and logos jagged.
  module Picture
    MAX_SAMPLES = 4
    module_function

    # Fills the size and crops what does not fit.
    def cover(path, width, height)
      source_width, source_height, pixels = decode(path)
      scale = [source_width.fdiv(width), source_height.fdiv(height)].min
      element(source_width, pixels, width, height, scale,
        left: (source_width - width * scale) / 2, top: (source_height - height * scale) / 2)
    end

    # Fits into the size and keeps the proportions.
    def contain(path, max_width, max_height)
      if File.extname(path).casecmp?(".svg")
        svg = Zaniah::SVG.open(path)
        scale = [max_width.fdiv(svg.width), max_height.fdiv(svg.height)].min
        return svg.style(width: svg.width * scale, height: svg.height * scale)
      end
      source_width, source_height, pixels = decode(path)
      scale = [source_width.fdiv(max_width), source_height.fdiv(max_height)].max
      element(source_width, pixels, [(source_width / scale).round, 1].max, [(source_height / scale).round, 1].max, scale)
    end

    def decode(path)
      bytes = File.binread(path)
      return Zaniah::JPEG.decode(bytes) if bytes.start_with?("\xFF\xD8".b)
      return Zaniah::PNG.decode(bytes) unless bytes.start_with?("GIF8")
      width, height, frames = Zaniah::GIF.decode(bytes)
      [width, height, frames.first.pixels]
    end

    def element(source_width, pixels, width, height, scale, left: 0, top: 0)
      columns = samples(width, scale, left, source_width - 1)
      rows = Hash.new { |cache, y| cache[y] = pixels.byteslice(y * source_width * 4, source_width * 4).unpack("N*") }
      output = samples(height, scale, top, pixels.bytesize / source_width / 4 - 1).map do |lines|
        rows.delete_if { |y, _row| y < lines.first }
        average(lines.map { |y| rows[y] }, columns)
      end
      Zaniah::Image.from_bytes(Zaniah::PNG.encode(width, height, output.join), format: :png).style(width: width, height: height)
    end

    # The source positions that each output position averages, spread over at least one source pixel.
    def samples(length, scale, start, last)
      count = scale < 1 ? MAX_SAMPLES : scale.ceil.clamp(1, MAX_SAMPLES)
      Array.new(length) do |index|
        center = start + (index + 0.5) * scale
        Array.new(count) { |sample| (center + ((sample + 0.5) / count - 0.5) * [scale, 1].max).floor.clamp(0, last) }
      end
    end

    # Colors count by their alpha, so that transparent pixels do not darken an edge.
    def average(rows, columns)
      count = rows.length * columns.first.length
      columns.map do |xs|
        red = green = blue = alpha = 0
        rows.each do |row|
          xs.each do |x|
            pixel = row[x]
            opacity = pixel & 255
            alpha += opacity
            red += (pixel >> 24) * opacity
            green += (pixel >> 16 & 255) * opacity
            blue += (pixel >> 8 & 255) * opacity
          end
        end
        alpha.zero? ? 0 : (red / alpha) << 24 | (green / alpha) << 16 | (blue / alpha) << 8 | alpha / count
      end.pack("N*")
    end
    private_class_method :decode, :element, :samples, :average
  end

  module Templates
    class Default
      SIZE = [1200, 630].freeze
      PADDING = 72
      TITLE_HEIGHT = 300
      TAG_SIZE = 18
      TAG_LINES = 2

      def initialize(theme: Zaniah::Theme.dark, accent: nil)
        @theme = theme
        @accent = accent ? parse_color(accent) : theme.colors.accent
      end

      def call(source, renderer)
        accent = source.accent ? parse_color(source.accent) : @accent
        root = backdrop(Zaniah::Div.new.flex_col.p(PADDING).gap(20).bg(@theme.colors.background), source, renderer)
          .child(brand(source))
          .child(Zaniah::Text.new([source.author, source.date].compact.join(" · "), size: 20, color: accent, wrap: :word, kinsoku: :hanging))
          .child(title(source, renderer, self.class::TITLE_HEIGHT))
          .child(Zaniah::Text.new(tags(source, renderer), size: TAG_SIZE, color: @theme.colors.text_muted, wrap: :word, kinsoku: :hanging))
        root
      end

      private

      # The photo keeps a quarter of its strength, so that the theme's text stays legible on it.
      def backdrop(root, source, renderer)
        return root unless source.background
        # Zaniah places absolute children inside the padding.
        frame = {position: :absolute, left: -PADDING, top: -PADDING, width: renderer.width, height: renderer.height}
        root.child(Picture.cover(source.background, renderer.width, renderer.height).style(**frame))
          .child(Zaniah::Div.new.style(**frame).bg(@theme.colors.background.with_alpha(0.75)))
      rescue SystemCallError, ArgumentError => error
        raise Error, "cannot read background #{source.background}: #{error.message}"
      end

      # The height is what the title may take of a standard image; other sizes scale it.
      def title(source, renderer, height)
        size = renderer.fit_size(source.title, max_width: renderer.width - PADDING * 2, max_height: renderer.height * height / SIZE[1])
        Zaniah::Text.new(source.title, size: size, color: @theme.colors.text, wrap: :word, kinsoku: :hanging)
      end

      # Whole tags on each line. Further lines would push the description off the image.
      def tags(source, renderer)
        lines = source.tags.map { |tag| "##{tag}" }.each_with_object([]) do |tag, rows|
          line = [rows.last, tag].compact.join("  ")
          fits = !renderer.typesetter || renderer.typesetter.layout_line(line, size: TAG_SIZE).width <= renderer.width - PADDING * 2
          rows.last && fits ? rows[-1] = line : rows << tag
        end
        lines.first(TAG_LINES).join("\n")
      end

      def parse_color(value)
        Zaniah::Color.parse(value)
      rescue ArgumentError => error
        raise Error, "invalid accent #{value.inspect}: #{error.message}"
      end

      def brand(source)
        path = source.avatar || source.logo
        return Zaniah::Div.new.h(1) if path.to_s.empty?
        Picture.contain(path, 320, 64)
      rescue SystemCallError, ArgumentError, Zaniah::Error => error
        raise Error, "cannot read #{source.avatar ? "avatar" : "logo"} #{path}: #{error.message}"
      end
    end

    class Minimal < Default
      def call(source, renderer)
        backdrop(Zaniah::Div.new.flex_col.justify_center.p(PADDING).bg(@theme.colors.background), source, renderer)
          .child(title(source, renderer, 420))
      end
    end

    class Feature < Default
      TITLE_HEIGHT = 220
      DESCRIPTION_SIZES = [28, 24, 20, 16].freeze

      def call(source, renderer)
        return super if source.description.to_s.empty?
        super.child(Zaniah::Text.new(source.description, size: description_size(source, renderer),
          color: @theme.colors.text_muted, wrap: :word, kinsoku: :hanging))
      end

      private

      def description_size(source, renderer)
        return DESCRIPTION_SIZES.last unless renderer.typesetter
        DESCRIPTION_SIZES.find do |size|
          renderer.typesetter.layout_paragraph(source.description, width: renderer.width - PADDING * 2, size: size,
            wrap: :word, kinsoku: :hanging).height <= renderer.height * 100 / SIZE[1]
        end || DESCRIPTION_SIZES.last
      end
    end

    module_function

    def resolve(name, theme: Zaniah::Theme.dark)
      if name.to_s.end_with?(".rb") && File.file?(name.to_s)
        path = File.expand_path(name.to_s)
        value = eval(File.read(path, encoding: "UTF-8"), TOPLEVEL_BINDING, path, 1)
        return value if value.respond_to?(:call)
        raise Error, "template file must return a callable"
      end
      case name.to_s
      when "default" then Default.new(theme: theme)
      when "minimal" then Minimal.new(theme: theme)
      when "feature" then Feature.new(theme: theme)
      else raise Error, "unknown template: #{name}"
      end
    end
  end

  class Renderer
    SIZE = [1200, 630].freeze
    FONTS = Dir[File.expand_path("../assets/fonts/*.{ttf,otf}", __dir__)].freeze

    attr_reader :theme, :width, :height, :typesetter

    def initialize(theme: Zaniah::Theme.dark, width: SIZE[0], height: SIZE[1], font_dir: nil)
      @theme, @width, @height, @font_dir = theme, width, height, font_dir
      fonts = Zaniah::TextSystem::FontDB.new(paths: font_dir ? font_files(font_dir) : FONTS)
      @font = fonts.find(family: theme.typography.font_sans)
      # Installed fonts only supply the characters that the bundled font lacks.
      @font_db = font_dir ? fonts : Zaniah::TextSystem::FontDB.new
      @text_system = Zaniah::TextSystem::Renderer.new(font: @font, font_db: @font_db)
      @typesetter = Zaniah::TextSystem::Typesetter.new(font: @font, font_db: @font_db)
    rescue Error
      raise
    rescue StandardError
      @font_db = @font = @text_system = @typesetter = nil
    end

    def fit_size(text, max_width:, max_height:)
      return Sizing.fit_size(text, max_width: max_width, max_height: max_height, typesetter: @typesetter) if @typesetter
      Sizing::SIZES.last
    end

    def cache_key
      [@width, @height, @font_dir, @theme.inspect].join("\0")
    end

    def render(source, template: Templates::Default.new(theme: @theme))
      app = Zaniah::App.new
      window = app.open_window(backend: :headless, width: @width, height: @height)
      app.global(:theme, @theme)
      window.text_system = @text_system if @text_system
      window.draw { template.call(source, self) }
      window.tick
      device = window.device
      Zaniah::PNG.encode(device.width.to_i, device.height.to_i, device.pixels)
    ensure
      window&.close
    end

    private

    def font_files(paths)
      files = Array(paths).flat_map do |path|
        File.directory?(path) ? Dir.glob("**/*.{ttf,otf,ttc,otc}", File::FNM_CASEFOLD, base: path).sort.map { |file| File.join(path, file) } : [path]
      end
      raise Error, "no fonts found in #{Array(paths).join(", ")}" unless files.any? { |file| File.file?(file) }
      files
    end
  end

  class Batch
    def initialize(renderer: Renderer.new, template: :default)
      @renderer, @template = renderer, template
    end

    def render(paths, out_dir:, force: false)
      destinations = paths.sort.uniq.group_by { |path| File.join(out_dir, "#{File.basename(path, ".*")}.png") }
      destinations.each do |destination, sources|
        raise Error, "#{sources.join(" and ")} would both write #{destination}; use separate output directories" if sources.length > 1
      end
      FileUtils.mkdir_p(out_dir)
      failures = []
      written = destinations.filter_map do |destination, (path)|
        source = Input.read(path)
        template = source.template || @template
        signature = signature(path, source, template)
        state_path = "#{destination}.json"
        next if !force && File.file?(destination) && File.file?(state_path) && File.read(state_path).include?(signature)
        png = @renderer.render(source, template: Templates.resolve(template, theme: @renderer.theme))
        File.binwrite(destination, png)
        File.write(state_path, "{\"sha256\":\"#{signature}\"}\n")
        destination
      rescue Error, Zaniah::Error, ArgumentError, SystemCallError => error
        failures << "#{path}: #{error.message}"
        nil
      end
      raise Error, failures.join("\nmirzam: ") if failures.any?
      written
    end

    private

    # Everything that decides the pixels: the input, the files it refers to, and this version of Mirzam.
    def signature(path, source, template)
      files = [path, template.to_s, source.logo, source.avatar, source.background].map { |file| file && File.file?(file) ? Digest::SHA256.file(file).hexdigest : file.to_s }
      Digest::SHA256.hexdigest([VERSION, *files, @renderer.cache_key].join("\0"))
    end
  end

  module_function

  def theme(value)
    return value if value.respond_to?(:colors)
    return Zaniah::Theme.public_send(value) if %w[dark light high_contrast].include?(value.to_s)
    begin
      require "auva"
    rescue LoadError
      raise Error, File.file?(value.to_s) ? "theme files need the auva gem: #{value}" : "unknown theme: #{value}"
    end
    File.file?(value.to_s) ? Auva.load(value) : Auva.builtin(value)
  rescue Error
    raise
  rescue StandardError => error
    raise Error, "invalid theme #{value}: #{error.message}"
  end

  def render(title:, author: nil, date: nil, tags: [], description: nil, accent: nil, logo: nil, avatar: nil,
    background: nil, template: :default, theme: :dark, width: 1200, height: 630, font_dir: nil)
    source = Source.new(title: title.to_s, author: author&.to_s, date: date&.to_s,
      tags: Array(tags).map(&:to_s), description: description&.to_s, accent: accent, template: template.to_sym,
      logo: logo&.to_s, avatar: avatar&.to_s, background: background&.to_s)
    selected_theme = theme(theme)
    Renderer.new(theme: selected_theme, width: width, height: height, font_dir: font_dir)
      .render(source, template: Templates.resolve(template, theme: selected_theme))
  end

  class CLI
    def self.run(argv, out: $stdout, err: $stderr)
      command = %w[render batch templates preview].include?(argv.first) ? argv.shift : "render"
      case command
      when "templates"
        out.puts %w[default minimal feature]
        return 0
      when "render", "preview" then render(argv)
      when "batch" then batch(argv, err)
      end
    rescue OptionParser::ParseError, SystemCallError, ArgumentError, Zaniah::Error, Error => error
      err.puts "mirzam: #{error.message}"
      1
    end

    def self.render(argv)
      options = {out: "mirzam.png", input: nil, template: nil, **RENDERING}
      metadata = {}
      OptionParser.new do |opts|
        opts.banner = "Usage: mirzam render [TITLE] [options]"
        opts.on("--input PATH", "read metadata from a Markdown or JSON file") { |v| options[:input] = v }
        %i[title author date description accent logo avatar background].each do |name|
          opts.on("--#{name} VALUE", "set or override #{name}") { |v| metadata[name] = v }
        end
        opts.on("--tag TAG", "add a tag; repeat for more") { |v| metadata[:tags] = [*metadata[:tags], v] }
        opts.on("--out PATH", "write the PNG here (default: mirzam.png)") { |v| options[:out] = v }
        opts.on("--template NAME", "default, minimal, feature, or a Ruby file") { |v| options[:template] = v.to_sym }
        rendering_options(opts, options)
      end.parse!(argv)
      metadata[:title] ||= argv.first if argv.first
      raise Error, "expected --input PATH or a title" unless options[:input] || metadata[:title]
      source = options[:input] ? Input.read(options[:input]).with(**metadata) : Source.from(metadata)
      renderer = renderer(options)
      template = Templates.resolve(source.template || options[:template] || :default, theme: renderer.theme)
      png = renderer.render(source, template: template)
      FileUtils.mkdir_p(File.dirname(options[:out]))
      File.binwrite(options[:out], png)
      0
    end

    def self.batch(argv, err)
      options = {out_dir: "public/ogp", template: :default, force: false, **RENDERING}
      OptionParser.new do |opts|
        opts.banner = "Usage: mirzam batch PATTERN... [options]"
        opts.on("--out-dir DIR", "write PNGs here (default: public/ogp)") { |v| options[:out_dir] = v }
        opts.on("--template NAME", "default, minimal, feature, or a Ruby file") { |v| options[:template] = v.to_sym }
        opts.on("--force", "render unchanged files too") { options[:force] = true }
        rendering_options(opts, options)
      end.parse!(argv)
      raise Error, "batch requires a file or glob" if argv.empty?
      paths = argv.flat_map do |pattern|
        next [pattern] if File.file?(pattern)
        Dir[pattern].tap { |matches| err.puts "mirzam: warning: no files match #{pattern}" if matches.empty? }
      end
      Batch.new(renderer: renderer(options), template: options[:template]).render(paths, out_dir: options[:out_dir], force: options[:force])
      0
    end

    RENDERING = {theme: :dark, width: 1200, height: 630, font_dir: nil}.freeze

    def self.rendering_options(opts, options)
      opts.on("--theme NAME", "dark, light, high_contrast, or a token file") { |v| options[:theme] = v }
      opts.on("--size WIDTHxHEIGHT", /\A(\d+)x(\d+)\z/, "image size (default: 1200x630)") { |_, width, height| options.update(width: width.to_i, height: height.to_i) }
      opts.on("--font-dir PATH", "use only the fonts in this directory") { |v| options[:font_dir] = v }
    end

    def self.renderer(options)
      Renderer.new(theme: Mirzam.theme(options[:theme]), **options.slice(:width, :height, :font_dir))
    end
    private_class_method :render, :batch, :rendering_options, :renderer
    private_constant :RENDERING
  end
end
