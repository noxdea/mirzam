# Changelog

## Unreleased

- Report a logo or an avatar that is missing or cannot be decoded. The image was written without it.

## 0.1.2 - 2026-12-28

- Wrap the tags and the author instead of cutting them off at the edge. Tags that do not fit on two lines are left out.
- Finish a batch when some inputs are invalid, and report each of them by its path and line.

## 0.1.1 - 2026-12-24

- Require Zaniah 0.12.5, which decodes the JPEG images.
- Draw a `background` photo behind any built-in template, cropped to the image and dimmed for legibility.
- Keep the proportions of logos and avatars, scale them smoothly, and accept SVG files.
- Enlarge the description of the `feature` template from 16 pixels to at most 28, as space allows.
- Wrap long titles and descriptions instead of cutting them off at the edge, and fit titles to the size passed with `--size`.
- Draw characters missing from the bundled font, such as Japanese, with installed fonts.
- Make `--font-dir` work with a directory, and use only its fonts.
- Apply `accent` in the default template, and drop the stray separator when the author or date is missing.
- Apply `--theme` in `batch`, rebuild when a logo, avatar, template, or Mirzam itself changes, and refuse inputs that would overwrite each other's image.
- Report invalid sizes, accents, encodings, themes, and missing arguments without a backtrace, and warn when a batch pattern matches nothing.
- Create the directory for `--out`.
- Use the first Markdown heading when front matter has no title.
- Add `--description`, `--accent`, `--date`, `--tag`, `--logo`, and `--avatar` to `render`.

## 0.1.0 - 2026-09-20

- Initial release.
