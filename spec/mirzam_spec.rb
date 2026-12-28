# frozen_string_literal: true

require "tempfile"
require "stringio"
require "fileutils"

RSpec.describe Mirzam do
  it "parses front matter and normalizes optional values" do
    source = Mirzam::FrontMatter.parse("---\ntitle: Hello\ntags: [ruby, ui]\n---\nbody")
    expect(source.title).to eq("Hello")
    expect(source.tags).to eq(%w[ruby ui])
  end

  it "rejects missing titles" do
    expect { Mirzam::Source.from(author: "x") }.to raise_error(Mirzam::Error)
  end

  it "selects a size when a typesetter measures paragraphs" do
    typesetter = instance_double("Typesetter")
    allow(typesetter).to receive(:layout_paragraph).and_return(instance_double("Paragraph", height: 100))
    expect(Mirzam::Sizing.fit_size("title", max_width: 100, max_height: 100, typesetter: typesetter)).to eq(64)
  end

  it "reads JSON metadata and rejects non-object input" do
    json = Tempfile.new(["mirzam", ".json"])
    json.write('{"title":"JSON title","tags":["ruby"]}')
    json.close
    expect(Mirzam::Input.read(json.path).title).to eq("JSON title")
    File.write(json.path, '[]')
    expect { Mirzam::Input.read(json.path) }.to raise_error(Mirzam::Error, /mapping/)
  ensure
    json&.unlink
  end

  it "keeps image branding metadata and uses a bundled font" do
    source = Mirzam::Source.from(title: "Title", logo: "logo.png", avatar: "avatar.png")
    expect(source.logo).to eq("logo.png")
    expect(source.avatar).to eq("avatar.png")
    expect(Mirzam::Renderer::FONTS).not_to be_empty
  end

  it "resolves image metadata relative to the input document" do
    dir = Dir.mktmpdir("mirzam-assets")
    path = File.join(dir, "post.md")
    File.write(path, "---\ntitle: Title\nlogo: assets/logo.png\n---\n")
    expect(Mirzam::Input.read(path).logo).to eq(File.join(dir, "assets/logo.png"))
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "parses UTF-8 titles without splitting multibyte characters" do
    title = [0x65e5, 0x672c, 0x8a9e].pack("U*")
    source = Mirzam::FrontMatter.parse("---\ntitle: #{title}\n---\n")
    expect(source.title).to eq(title)
  end

  it "accepts a UTF-8 BOM before front matter" do
    source = Mirzam::FrontMatter.parse("\uFEFF---\ntitle: BOM\n---\n本文")
    expect(source.title).to eq("BOM")
  end

  it "accepts a UTF-8 BOM before JSON metadata" do
    file = Tempfile.new(["mirzam", ".json"])
    file.write("\uFEFF{\"title\":\"BOM\"}")
    file.close
    expect(Mirzam::Input.read(file.path).title).to eq("BOM")
  ensure
    file&.unlink
  end

  def cli(*arguments)
    out, err = StringIO.new, StringIO.new
    [Mirzam::CLI.run(arguments, out: out, err: err), err.string]
  end

  def pixels(png)
    width, height, rgba = Zaniah::PNG.decode(png)
    [width, height, rgba.unpack("N*").each_slice(width).to_a]
  end

  def channels(pixel) = [pixel].pack("N").bytes

  # The bounding box of everything that differs from the background, as [left, top, right, bottom].
  def ink(png)
    _width, _height, rows = pixels(png)
    background = rows.first.first
    marked = rows.each_with_index.select { |row, _y| row.any? { |pixel| pixel != background } }
    columns = marked.flat_map { |row, _y| [row.index { |pixel| pixel != background }, row.rindex { |pixel| pixel != background }] }
    [columns.min, marked.first.last, columns.max, marked.last.last]
  end

  it "wraps many tags and a long author inside the padding" do
    tags = Array.new(60) { |index| "tag-number-#{index}" }
    left, _top, right, bottom = ink(Mirzam.render(title: "Short", author: "name " * 60, tags: tags))
    expect(left).to be >= 70
    expect(right).to be_between(1000, 1130)
    expect(bottom).to be <= 400
    expect(Mirzam.render(title: "Short", tags: tags)).to eq(Mirzam.render(title: "Short", tags: tags + ["one-more"]))
  end

  it "wraps long titles inside the padding at any size" do
    title = "A title that is far too long to fit on one line of an image and has to wrap several times"
    [[1200, 630], [600, 315]].each do |width, height|
      %i[default minimal].each do |template|
        left, top, right, bottom = ink(Mirzam.render(title: title, template: template, width: width, height: height))
        expect([left, top]).to all(be >= 70)
        expect(right).to be <= width - 70
        expect(bottom).to be <= height - 60
        expect(bottom - top).to be > 50
      end
    end
  end

  it "applies the accent in the default template and omits an empty separator" do
    accented = pixels(Mirzam.render(title: "T", author: "me", accent: "#ff0000")).last.flatten
    expect(accented).to include(0xff0000ff)
    expect(Mirzam.render(title: "T", author: "me")).to eq(Mirzam.render(title: "T", date: "me"))
    expect { Mirzam.render(title: "T", accent: "red-ish") }.to raise_error(Mirzam::Error, /invalid accent "red-ish"/)
  end

  it "loads fonts from a directory and rejects one without fonts" do
    Dir.mktmpdir do |dir|
      expect { Mirzam.render(title: "T", font_dir: dir) }.to raise_error(Mirzam::Error, /no fonts found/)
      FileUtils.cp(Mirzam::Renderer::FONTS.first, dir)
      expect(Mirzam.render(title: "T", font_dir: dir)).to eq(Mirzam.render(title: "T"))
    end
  end

  it "falls back to the first heading for the title" do
    expect(Mirzam::FrontMatter.parse("---\r\nauthor: me\r\n---\r\ntext\r\n\r\n## From heading ##\r\n").title).to eq("From heading")
    expect(Mirzam::FrontMatter.parse("# Only heading\n\nbody").title).to eq("Only heading")
    expect { Mirzam::FrontMatter.parse("---\ntitle:\n---\n# Heading") }.to raise_error(Mirzam::Error, /requires title/)
  end

  it "accepts non-string keys and values and rejects invalid UTF-8" do
    source = Mirzam::FrontMatter.parse("---\n1: x\ntitle: 2026\ntags: 7\n---\n")
    expect([source.title, source.tags]).to eq(["2026", ["7"]])
    expect(Mirzam::Renderer.new.render(source)).to start_with("\x89PNG".b)
    expect { Mirzam::FrontMatter.parse("---\ntitle: \xff\n---\n") }.to raise_error(Mirzam::Error, /UTF-8/)
  end

  it "renders from command-line metadata into a new directory" do
    Dir.mktmpdir do |dir|
      post, out = File.join(dir, "post.md"), File.join(dir, "new", "card.png")
      File.write(post, "---\ntitle: From file\nauthor: file\n---\n")
      expect(cli("render", "--input", post, "--author", "me", "--date", "2026", "--tag", "a", "--tag", "b", "--accent", "#0f0", "--out", out)).to eq([0, ""])
      expect(File.binread(out)).to eq(Mirzam.render(title: "From file", author: "me", date: "2026", tags: %w[a b], accent: "#0f0"))
    end
  end

  it "reports usage errors without a backtrace" do
    [[["render"], /expected --input PATH or a title/], [["batch"], /file or glob/], [["T", "--size", "600"], /--size/], [["T", "--size", "0x0"], /viewport/],
      [["T", "--theme", "nope"], /theme: nope|theme nope(?!.*uninitialized)/], [["--input", Dir.tmpdir], /.+/]].each do |arguments, message|
      expect(cli(*arguments)).to match([1, a_string_matching(/\Amirzam: /).and(match(message))])
    end
  end

  it "applies the theme in a batch and rebuilds when a referenced file changes" do
    Dir.mktmpdir do |dir|
      post, logo, out = File.join(dir, "post.md"), File.join(dir, "logo.png"), File.join(dir, "out")
      File.write(post, "---\ntitle: Batch\nlogo: logo.png\n---\n")
      File.binwrite(logo, Zaniah::PNG.encode(1, 1, "\xff\x00\x00\xff".b))
      batch = -> { cli("batch", post, "--out-dir", out, "--theme", "light") }
      expect(batch.call).to eq([0, ""])
      image = File.join(out, "post.png")
      first = File.binread(image)
      expect(pixels(first).last.first.first).to eq(pixels(Mirzam.render(title: "x", theme: :light)).last.first.first)
      File.binwrite(logo, Zaniah::PNG.encode(1, 1, "\x00\xff\x00\xff".b))
      batch.call
      expect(File.binread(image)).not_to eq(first)
    end
  end

  it "fills the image with a dimmed background and rebuilds when it changes" do
    Dir.mktmpdir do |dir|
      halves = ->(left, right) { Zaniah::PNG.encode(300, 90, (left.b * 150 + right.b * 150) * 90) }
      photo = File.join(dir, "photo.png")
      File.binwrite(photo, halves.call("\xff\x00\x00\xff", "\x00\x00\xff\xff"))
      post, out = File.join(dir, "post.md"), File.join(dir, "out")
      File.write(post, "---\ntitle: T\nogp:\n  background: photo.png\n---\n")
      %w[default minimal feature].each do |template|
        expect(cli("batch", post, "--out-dir", out, "--template", template, "--size", "200x100")).to eq([0, ""])
        rows = pixels(File.binread(File.join(out, "post.png"))).last
        left, right = channels(rows.first.first), channels(rows.last.last)
        expect(left[0]).to be > left[2] + 40
        expect(right[2]).to be > right[0] + 40
        expect([left, right].map(&:last)).to all(eq(255))
      end
      first = File.binread(File.join(out, "post.png"))
      File.binwrite(photo, halves.call("\x00\xff\x00\xff", "\x00\xff\x00\xff"))
      cli("batch", post, "--out-dir", out, "--template", "feature", "--size", "200x100")
      expect(File.binread(File.join(out, "post.png"))).not_to eq(first)
      File.delete(photo)
      expect(cli("batch", post, "--out-dir", out)).to match([1, /cannot read background .*photo\.png/])
    end
  end

  it "reports a logo or an avatar that it cannot read" do
    Dir.mktmpdir do |dir|
      expect { Mirzam.render(title: "T", logo: File.join(dir, "none.png")) }.to raise_error(Mirzam::Error, /cannot read logo .*none\.png/)
      { "a.png" => "text", "a.jpg" => "text", "a.gif" => "GIF89a", "a.svg" => "<svg", "b.svg" => "text", "a.txt" => "text" }.each do |name, content|
        File.binwrite(File.join(dir, name), content)
        expect { Mirzam.render(title: "T", logo: "none.png", avatar: File.join(dir, name)) }.to raise_error(Mirzam::Error, /cannot read avatar .*#{name}/), name
      end
      expect(Mirzam.render(title: "T", logo: "")).to eq(Mirzam.render(title: "T"))
    end
  end

  it "scales pictures smoothly and keeps the proportions of logos" do
    Dir.mktmpdir do |dir|
      stripes = File.join(dir, "stripes.png")
      File.binwrite(stripes, Zaniah::PNG.encode(1280, 256, "\xff\xff\xff\xff\x00\x00\x00\x00".b * 640 * 256))
      logo = Mirzam::Picture.contain(stripes, 320, 40)
      expect(logo.request_layout(nil).style.to_h).to include(width: 200, height: 40)
      svg = File.join(dir, "logo.svg")
      File.write(svg, '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 50"><path fill="#f00" d="M0 0h200v50H0z"/></svg>')
      image = pixels(Mirzam.render(title: "T", logo: svg)).last
      expect(channels(image[80][74])).to eq([255, 0, 0, 255])
      expect(channels(image[80][74 + 250])).to eq([255, 0, 0, 255])
      expect(channels(image[80][74 + 262])).not_to eq([255, 0, 0, 255])
      # White columns between transparent ones become half-transparent white, not gray.
      scaled = channels(pixels(Mirzam.render(title: "T", logo: stripes)).last[90][100])
      expect(scaled[0]).to be_between(120, 150)
    end
  end

  it "renders the other images of a batch and names the inputs that failed" do
    Dir.mktmpdir do |dir|
      {"a" => "title: \"x", "b" => "title: B", "c" => "title: C\naccent: nope", "d" => "title: D"}.each do |name, header|
        File.write(File.join(dir, "#{name}.md"), "---\n#{header}\n---\n")
      end
      out = File.join(dir, "out")
      code, message = cli("batch", File.join(dir, "*.md"), "--out-dir", out, "--size", "200x100")
      expect(code).to eq(1)
      expect(message.lines).to match([/\Amirzam: .*a\.md: invalid front matter at line [23]: found unexpected/, /\Amirzam: .*c\.md: invalid accent "nope"/])
      expect(Dir.children(out).grep(/png\z/).sort).to eq(%w[b.png d.png])
    end
  end

  it "refuses to overwrite one batch image with another and warns about empty patterns" do
    Dir.mktmpdir do |dir|
      %w[a b].each do |name|
        Dir.mkdir(File.join(dir, name))
        File.write(File.join(dir, name, "index.md"), "# #{name}")
      end
      out = File.join(dir, "out")
      expect(cli("batch", File.join(dir, "*", "index.md"), "--out-dir", out)).to match([1, /would both write/])
      expect(cli("batch", File.join(dir, "*.nope"), "--out-dir", out)).to match([0, /no files match/])
    end
  end

  it "skips images that are up to date unless forced" do
    Dir.mktmpdir do |dir|
      post, out = File.join(dir, "post.md"), File.join(dir, "out")
      image, state = File.join(out, "post.png"), File.join(out, "post.png.json")
      File.write(post, "# Post")
      batch = Mirzam::Batch.new(renderer: Mirzam::Renderer.new(width: 200, height: 100))
      render = ->(**options) { batch.render([post], out_dir: out, **options) }
      expect(render.call).to eq([image])
      expect(render.call).to eq([])
      expect(render.call(force: true)).to eq([image])
      [image, state].each do |file|
        File.delete(file)
        expect(render.call).to eq([image])
      end
      File.binwrite(image, "mine")
      expect(cli("batch", post, "--out-dir", out, "--size", "200x100")).to eq([0, ""])
      expect(File.binread(image)).to eq("mine")
      expect(cli("batch", post, "--out-dir", out, "--size", "200x100", "--force")).to eq([0, ""])
      expect(File.binread(image)).to start_with("\x89PNG".b)
      expect(Mirzam::Batch.new(renderer: Mirzam::Renderer.new(width: 220, height: 100)).render([post], out_dir: out)).to eq([image])
    end
  end

  it "lists the templates and draws with a template file" do
    out = StringIO.new
    expect(Mirzam::CLI.run(["templates"], out: out)).to eq(0)
    expect(out.string.split).to eq(%w[default minimal feature])
    Dir.mktmpdir do |dir|
      template, image = File.join(dir, "template.rb"), File.join(dir, "card.png")
      File.write(template, "->(source, renderer) { Zaniah::Div.new.w(renderer.width).h(renderer.height).bg(Zaniah::Color.parse(source.title)) }")
      expect(cli("#00ff00", "--template", template, "--out", image, "--size", "20x10")).to eq([0, ""])
      expect(pixels(File.binread(image))).to eq([20, 10, Array.new(10) { Array.new(20, 0x00ff00ff) }])
      File.write(template, "42")
      expect(cli("T", "--template", template, "--out", image)).to match([1, /must return a callable/])
      expect(cli("T", "--template", "nope", "--out", image)).to match([1, /unknown template: nope/])
    end
  end

  it "adds a description that fits to the feature template" do
    options = {title: "T", template: :feature}
    plain = Mirzam.render(**options)
    expect(plain).to eq(Mirzam.render(title: "T"))
    expect(Mirzam.render(title: "T", description: "words")).to eq(plain)
    _left, _top, _right, bottom = ink(plain)
    short, long = ["words", "many words " * 60].map { |text| ink(Mirzam.render(**options, description: text)) }
    expect(short.last).to be > bottom
    expect(long.last).to be_between(short.last + 40, 630 - 72)
    expect(long[2]).to be_between(1000, 1130)
  end

  it "rejects front matter that is open, no mapping, or holds other objects" do
    {"---\ntitle: T" => /not closed/, "---\n- a\n---\n" => /must be a mapping/, "---\ntitle: !ruby/object:Object {}\n---\n" => /invalid front matter: /,
     "---\na: &a T\ntitle: *a\n---\n" => /invalid front matter: /, "---\na: 1\nb: [\n---\n" => /at line [345]/}.each do |text, message|
      expect { Mirzam::FrontMatter.parse(text) }.to raise_error(Mirzam::Error, message)
    end
    expect(Mirzam::FrontMatter.parse("---\ntitle: T\nogp: {template: minimal, accent: red}\n---\n").to_h).to include(template: :minimal, accent: "red")
  end

  # Draws one element alone, as [width, height, rows of pixels].
  def draw(width, height, &block)
    pixels(Mirzam::Renderer.new(width: width, height: height).render(nil, template: ->(_source, _renderer) { block.call }))
  end

  def picture(dir, width, height)
    File.join(dir, "picture-#{width}x#{height}.png").tap do |path|
      File.binwrite(path, Zaniah::PNG.encode(width, height, Array.new(height) { |y| Array.new(width) { |x| yield(x, y) } }.flatten.pack("N*")))
    end
  end

  it "averages the pixels that each output pixel covers" do
    Dir.mktmpdir do |dir|
      color = ->(x, y) { (x * 20 + 3) << 24 | (y * 30 + 5) << 16 | (x * 7 + y * 11) << 8 | 255 }
      cover = ->(path, width, height) { draw(width, height) { Mirzam::Picture.cover(path, width, height) } }
      expect(cover.call(picture(dir, 3, 2, &color), 3, 2)).to eq([3, 2, Array.new(2) { |y| Array.new(3) { |x| color[x, y] } }])
      expect(cover.call(picture(dir, 9, 6, &color), 3, 2)).to eq([3, 2, Array.new(2) { |y| Array.new(3) { |x| color[x * 3 + 1, y * 3 + 1] } }])
      stripe = picture(dir, 3, 3) { |x, y| x == 2 && y == 2 ? 0xffffffff : 0xff }
      expect(cover.call(stripe, 1, 1).last).to eq([[0x1c1c1cff]])
      # What does not fit is cut off on both sides.
      expect(cover.call(picture(dir, 12, 4, &color), 2, 2).last.map { |row| row.map { |pixel| channels(pixel)[0] } }).to eq([[93, 133]] * 2)
      expect(cover.call(picture(dir, 4, 8, &color), 2, 2).last.map { |row| channels(row[0])[1] }).to eq([80, 140])
      # Enlarged pictures blend neighbours, and the edges stay what they are.
      wide = cover.call(picture(dir, 2, 1) { |x, _y| x.zero? ? 0x000000ff : 0xc86428ff }, 4, 2).last
      expect(wide).to eq([[0x000000ff, 0x32190aff, 0x964b1eff, 0xc86428ff]] * 2)
      tall = cover.call(picture(dir, 1, 3) { |_x, y| [0x000000ff, 0x646464ff, 0xc8c8c8ff][y] }, 2, 6).last
      expect(tall.map { |row| channels(row.first).first }).to eq([0, 25, 75, 125, 175, 200])
    end
  end

  it "keeps a transparent area transparent and a thin picture visible" do
    Dir.mktmpdir do |dir|
      clear = picture(dir, 4, 4) { 0xffffff00 }
      expect(draw(4, 4) { Mirzam::Picture.cover(clear, 4, 4) }).to eq(draw(4, 4) { Zaniah::Div.new })
      sizes = [[900, 1], [1, 900]].map do |width, height|
        Mirzam::Picture.contain(picture(dir, width, height) { 255 }, 90, 90).request_layout(nil).style.to_h.values_at(:width, :height)
      end
      expect(sizes).to eq([[90, 1], [1, 90]])
    end
  end

  it "reads JPEG and GIF pictures" do
    Dir.mktmpdir do |dir|
      table = "#{"\x01"}#{"\0" * 16}".b
      jpeg = "\xFF\xD8\xFF\xDB\0\x43\0".b + "\x01" * 64 + "\xFF\xC0\0\x0B\x08\0\x08\0\x08\x01\x01\x11\0".b +
        "\xFF\xC4\0\x14\0".b + table + "\xFF\xC4\0\x14\x10".b + table + "\xFF\xDA\0\x08\x01\x01\0\0\x3F\0\x3F\xFF\xD9".b
      gif = "GIF89a\x01\0\x01\0\x80\0\0\xFF\0\0\0\0\0,\0\0\0\0\x01\0\x01\0\0\x02\x02D\x01\0;".b
      { "a.jpg" => [jpeg, 0x808080ff], "a.gif" => [gif, 0xff0000ff] }.each do |name, (bytes, color)|
        path = File.join(dir, name)
        File.binwrite(path, bytes)
        expect(draw(1, 1) { Mirzam::Picture.cover(path, 1, 1) }).to eq([1, 1, [[color]]]), name
      end
    end
  end

  it "fills two lines with whole tags" do
    short = ink(Mirzam.render(title: "I", tags: %w[I] * 60))
    _left, _top, right, bottom = ink(Mirzam.render(title: "I", tags: %w[I] * 300))
    expect(right).to be_between(1100, 1128)
    expect(bottom).to eq(short.last)
  end

  it "draws a description as large as its space allows" do
    plain = Mirzam.render(title: "I", template: :feature)
    typesetter = Mirzam::Renderer.new.typesetter
    words = ->(count) { (["H"] * count).join(" ") }
    # The height of the first letter below the tags.
    letter = lambda do |count|
      rows = pixels(Mirzam.render(title: "I", template: :feature, description: words.call(count))).last.drop(ink(plain).last + 1)
      rows.map(&:uniq).drop_while { |row| row.length == 1 }.take_while { |row| row.length > 1 }.length
    end
    fits = (1..).find { |count| typesetter.layout_paragraph(words.call(count), width: 1056, size: 28, wrap: :word, kinsoku: :hanging).height > 100 } - 1
    expect(letter.call(fits)).to eq(letter.call(1))
    expect(letter.call(fits + 1)).to be < letter.call(1)
    expect(letter.call(fits * 10)).to be < letter.call(fits + 1)
  end

  it "uses the smallest title without fonts to measure" do
    expect(Mirzam::Sizing.fit_size("title", max_width: 100, max_height: 100)).to eq(20)
  end

  it "accepts a theme object" do
    expect(Mirzam.render(title: "T", theme: Zaniah::Theme.light)).to eq(Mirzam.render(title: "T", theme: :light))
  end

  it "names the line of an error in front matter and in a template file" do
    expect { Mirzam::FrontMatter.parse("---\na: b: c\n---\n") }.to raise_error(Mirzam::Error, /at line 2: /)
    Dir.mktmpdir do |dir|
      template = File.join(dir, "template.rb")
      File.write(template, "\n->(_source, _renderer) { raise ArgumentError, \"line \#{__LINE__}\" }")
      expect(cli("T", "--template", template)).to eq([1, "mirzam: line 2\n"])
      expect(cli("T", "--template", File.join(dir, "none.rb"))).to match([1, /unknown template: .*none\.rb/])
    end
  end

  it "reads a batch input whose name looks like a pattern" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "post[1].md"), "# Post")
      expect(cli("batch", File.join(dir, "post[1].md"), "--out-dir", dir, "--size", "200x100")).to eq([0, ""])
      expect(File).to exist(File.join(dir, "post[1].png"))
    end
  end

  it "shows how to use each command" do
    { "render" => /\AUsage: mirzam render \[TITLE\]/, "batch" => /\AUsage: mirzam batch PATTERN/ }.each do |command, usage|
      expect { expect { cli(command, "--help") }.to raise_error(SystemExit) }.to output(usage).to_stdout
    end
  end

  it "gives the theme to the components of a template" do
    require "zaniah/ui"
    component = Class.new(Zaniah::UI::Component) { def build(cx) = Zaniah::Div.new.w(2).h(1).bg(cx.theme.colors.background) }
    theme = Zaniah::Theme.light.with(colors: Zaniah::Theme.light.colors.with(background: Zaniah::Color.parse("#123456")))
    image = Mirzam::Renderer.new(theme: theme, width: 2, height: 1).render(nil, template: ->(*) { component.new })
    expect(pixels(image).last).to eq([[0x123456ff] * 2])
  end
end
