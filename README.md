# Office Reader

A Tern plugin that reads **.docx**, **.xlsx** and **.pptx** files as native
blocks, in a Word-like document layout — styled paragraphs, tables and inline
images — and lets you **edit Word (text documents) and Excel** in place.

Everything runs in Luau on the host: no Python, `pandoc` or Office install.
The OOXML package is opened with a built-in ZIP reader, its XML parts are
inflated with a pure-Luau DEFLATE decoder, and text/tables/images are pulled
out with a streaming XML scanner. Embedded images are extracted with the
system `unzip -p` (fast for multi-MB images) with a pure-Luau fallback.

## Install

```sh
tern plugin link  ~/src/office-reader   # develop in place, reloads on save
# or
tern plugin install github.com/<you>/office-reader
```

`tern plugin list` should show `office-reader … ready`.

## Open a file

Any plain open of a `.docx` / `.xlsx` / `.pptx` — Files pane, command palette,
Finder, `tern FILE` — opens in the Office Reader block (whatever placement:
tab, split, preview). Only a request to reveal a specific line keeps the
built-in view. The palette command **Toggle Office Reader for
.docx/.xlsx/.pptx opens** turns routing off; **Open with › Office Reader**
still works.

## Reading

- **Word / PowerPoint** render as a document: paragraphs with bold/italic/
  heading styling, tables as tables (first row as header), and inline images.
- **Excel** renders the current sheet as a grid (row numbers + column letters).

| Key | Does |
| --- | --- |
| `←` `→` (or `[` `]`, `h` `l`) | Previous / next sheet or slide |
| `g` / `G` | First / last section |
| `c` | Copy the current section as text (TSV for a sheet) |
| `r` | Reload from disk |
| `o` | Open the file as raw XML in the editor |
| `e` | Edit (see below) |

## Editing

Press `e`, or click **Edit**, when the document is editable:

- **Excel**: the current sheet as tab-separated rows (`Tab` between cells,
  `Enter` between rows).
- **Word**: paragraph text, one per line — only for documents that are pure
  text (no tables, no images). Documents with tables or images open read-only,
  so their structure is never destroyed.

| Key | Does |
| --- | --- |
| printable keys, `Enter`, `Tab`, `Backspace`, `Delete` | Edit |
| `←` `→` `↑` `↓` `Home` `End` | Move the caret |
| `⌃S` (or **Save**) | Rewrite the file and reload |
| `Esc` (or **Cancel**) | Discard |

Saving rebuilds the OOXML package:

- **Word**: each paragraph's runs become one run of the edited line; the
  paragraph's properties (`<w:pPr>`) and section properties are preserved.
- **Excel**: the sheet's `<sheetData>` is rebuilt; string cells become inline
  strings, numeric-looking cells become numbers; everything else (widths,
  merges, other sheets) is preserved. Cell styles/formulas become values.
- Entries are written uncompressed on save (larger, still valid). The round
  trip is verified against `python-docx` and `openpyxl`.

Saving is fail-safe: if the rewrite fails, nothing is written.

## Limits

- Files above **32 MiB** are refused before they are read.
- Only modern OOXML is read: `.docx .docm .dotx .xlsx .xlsm .xltx .pptx .pptm
  .ppsx`. Legacy binary `.doc/.xls/.ppt` are not supported.
- ZIP64 archives, encrypted entries, and methods other than stored/deflate are
  rejected with a clear message.
- Reading is text/tables/images; charts and embedded objects are not drawn.

## How it fits together

| File | Role |
| --- | --- |
| `host.luau` | The `reader` block: rich document view, grid, inline editor, image loading, save |
| `window.luau` | Open routing (all placements) and the on/off command |
| `extract.luau` | Format dispatch; `extract`, `rewrite`, `read_entry` |
| `docx.luau` / `xlsx.luau` / `pptx.luau` | Per-format reading and (docx/xlsx) rewriting |
| `zip.luau` / `zipwrite.luau` | Read a package / write one back (CRC-32, stored) |
| `inflate.luau` | Pure-Luau DEFLATE decompression |
| `xml.luau` | Streaming XML scanner with entity decoding |

## Type checking

```sh
tern plugin types .
```

writes `tern.d.luau`; point `luau-lsp` at it as in Tern's *Getting Started*.
