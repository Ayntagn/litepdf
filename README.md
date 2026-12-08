# LitePDF

LitePDF is an ultra-lightweight, native macOS PDF reader and editor built with **Swift 6, AppKit, PDFKit, Core Graphics, and Image I/O** — with zero third-party dependencies. Create nested bookmarks for documents without a table of contents, annotate multilingual text, manage and reorder pages in bulk, and save everything back as standard, interoperable PDF files. The packaged release targets **Apple Silicon on macOS 14 and later**.

## Quick Start

From the project root, launch a built app bundle directly, double-click `dist/LitePDF.app` in Finder, drag and drop PDFs into the window, or press `⌘O` to open:

```sh
open dist/LitePDF.app
```

Building from source requires an Xcode toolchain with Swift 6 support. The packaging script generates the app icon, compiles an optimized arm64 Release build, applies local ad-hoc signing, and verifies the packaged binary against a sample PDF:

```sh
./scripts/build_app.sh
swift test
```

## Features

- [x] **Multi-Page Reading & Overview**: Single Page (`⌘1`), Continuous (`⌘2`), Two-Up (`⌘3`), Two-Up Continuous (`⌘4`), and Book Mode (cover page displayed alone), plus an interactive **Page Overview Grid / Contact Sheet (`⌘6`)** with a live thumbnail size slider and multi-page selection.
- [x] **Native Multi-Tab & Reading Experience**: Native macOS window tabbing (`⌘T` / `⇧⌘[` / `⇧⌘]`), Back/Forward navigation history (`⌃⌘←` / `⌃⌘→`), Light / Sepia / Night (Dark Invert + Dark Aqua chrome) reading themes, interactive status-bar zoom presets, Hand/Pan tool (`H`), Document Info inspector (`⌘I`), password-protected PDF unlocking, Open Recent, and automatic reading position memory.
- [x] **Custom Tree Bookmarks**: Press `⌘D` to bookmark the current view or text selection. Create destinationless folders, rename, drag-reparent, indent, outdent, and update destinations—all saved cleanly to standard PDF `/Outlines`.
- [x] **Text Markups, Floating Quick Bar & Eraser**: Clean, zero-occlusion highlights, underlines, and strikethroughs across CJK and Latin selections (no floating PDFKit note bubbles; excerpts resolve dynamically in the sidebar). Selecting text pops up a frosted-glass **Quick Selection Bar** for one-click highlighting, underlining, notes, copy, or bookmarking. Press `⇧⌘A` for the collapsible Preview-style **Markup Toolbar** with inline color swatches, stroke width picker, and a dual-mode **Eraser (`E` / `⌃⌘X`)** supporting both Object Erase and Partial Ink stroke splitting with live red preview and single-step atomic undo.
- [x] **Fast Full-Text Search**: Multi-core text indexing with an evictable page-text cache, instant repeat queries, match-highlighted snippets, and multi-hit page highlighting.
- [x] **Hybrid Multi-Core Thumbnails & Batch Page Management**: Three-tier hybrid thumbnail engine (DCT subsampled JPEG fast path for scanned PDFs, direct Core Graphics rendering for annotation-free pages, and PDFKit fallback for annotated pages) with surgical per-page refresh and memory-pressure trimming. Both the thumbnail sidebar and Page Overview Grid support multi-page selection for batch rotate, delete, extract, duplicate, insert blank page, insert PDF, and drag-and-drop reorder—all with atomic undo.
- [x] **Format Conversion**: Export page ranges to PNG, JPEG, TXT, Markdown, HTML, or DOCX via `File → Export…` (`⌘E`) with multi-core background workers, progress reporting, and cancellation. Combine multiple images into a PDF via `File → Create PDF from Images…` (`⇧⌘I`).
- [x] **Native Printing**: Press `⌘P` for the standard macOS Print panel.

## Performance Benchmarks

Measured on an **Apple M5 MacBook Air (24 GB RAM)** with warm filesystem cache.

| arm64 App Bundle | Executable | Direct Dynamic Dependencies |
|---:|---:|---|
| 1,782,128 B | 1,686,944 B | 28 (all system-provided by macOS) |

| Metric | 1,000-Page Bilingual Text | 60-Page Scanned Images | 50-Page Vector Graphics |
|---|---:|---:|---:|
| Open `DocumentSession` (ms) | 38.31 | 32.11 | 23.88 |
| First 50 Thumbnails (ms) | **13.56** *(was 50.38, **3.7x**)* | **76.87** *(was 590.57, **7.7x**)* | **33.79** *(was 149.65, **4.4x**)* |
| Save Plain Sticky Note (ms) | **154.87** *(was 184.25)* | **189.11** *(was 217.85)* | **70.32** *(was 72.64)* |
| 144 DPI PNG Export (pages/s) | **65.69** *(was 31.03, **2.1x**)* | **25.59** *(was 10.16, **2.5x**)* | **52.52** *(was 16.36, **3.2x**)* |
| 144 DPI JPEG Export (pages/s) | **273.52–428.84** *(was 134.67)* | **75.84** *(was 25.99, **2.9x**)* | **179.73** *(was 47.08, **3.8x**)* |

- **Full-Text Search (1,000 pages)**: Cold search for `中文导航` (1,000 hits) takes **413.20 ms**; warm search for `Latin copy` (1,000 hits) takes **191.37 ms** *(was 571.46 ms, **3.0x**)*; warm targeted query takes **6.47 ms** *(**86.8x**)* with peak RSS bounded at **76.23 MiB**.
- **Single-Page Edit Refresh**: Adding annotations or rotating a page refreshes only the modified thumbnail in-place (**< 1 ms, 0 bytes serialized to disk**) without invalidating the rest of the cache.

## Keyboard Shortcuts

| Action | Shortcut |
|---|---|
| New Window / New Tab / Document Info | `⌘N` / `⌘T` / `⌘I` |
| Open / Save / Save As | `⌘O` / `⌘S` / `⇧⌘S` |
| Export / Create PDF from Images / Print | `⌘E` / `⇧⌘I` / `⌘P` |
| Undo / Redo / Copy Selection | `⌘Z` / `⇧⌘Z` / `⌘C` |
| Find / Find Next / Find Previous | `⌘F` / `⌘G` / `⇧⌘G` |
| Previous Page / Next Page / Go to Page | `⌘[` / `⌘]` / `⌘L` |
| First Page / Last Page / History Back / Forward | `⌥⌘↑` / `⌥⌘↓` / `⌃⌘←` / `⌃⌘→` |
| Single / Continuous / Two-Up / Two-Up Continuous / Page Grid | `⌘1` / `⌘2` / `⌘3` / `⌘4` / `⌘6` |
| Zoom In / Zoom Out / Actual Size / Hand Tool | `⌘+` / `⌘−` / `⌘0` / `H` |
| Rotate Clockwise / Counterclockwise | `⌘R` / `⇧⌘R` |
| Add Bookmark / Add Folder | `⌘D` / `⇧⌘D` |
| Rename / Delete Selected Bookmark | `Return` / `Delete` |
| Toggle Sidebar / Toggle Markup Toolbar | `⌃⌘S` / `⇧⌘A` |
| Thumbnails / Bookmarks / Annotations / Search Sidebar | `⌥⌘1` / `⌥⌘2` / `⌥⌘3` / `⌥⌘4` |
| Highlight / Underline / Strikethrough | `⌃⌘H` / `⌃⌘U` / `⌃⌘K` |
| Sticky Note / Text Box / Freehand Ink / Eraser | `⌃⌘N` / `⌃⌘T` / `⌃⌘I` / `E` or `⌃⌘X` |
| Rectangle / Ellipse / Line / Arrow | `⌃⌘R` / `⌃⌘E` / `⌃⌘L` / `⌃⌘A` |
| Return to Select Tool | `Esc` |

## Architecture

SwiftPM cleanly separates the `@MainActor` AppKit UI from off-main-actor document persistence, hybrid thumbnail rendering, parallel search, and format conversion.

| Module | Responsibility |
|---|---|
| `ReaderCore` | Sendable value models (`PageID`, `OutlineNode`, `AnnotationRecord`, `EditCommand`, `PageRangeParser`) and system memory-pressure monitoring. |
| `PDFKitEngine` | Standard `/Outlines` and PDF annotation codecs, Core Graphics zero-materialization inspection, parallel full-text search index, and page mutations. |
| `DocumentStore` | `DocumentSession`, undo/redo journal, single-stage fast-path & two-stage structural atomic save with independent reopen verification. |
| `ThumbnailPipeline` | Three-tier hybrid multi-core thumbnail pool (JPEG DCT / Core Graphics / PDFKit), cancellable visible-range prefetch, and byte-costed LRU cache. |
| `Conversion` | Bounded multi-core PNG/JPEG raster export, TXT/Markdown/HTML/DOCX text reflow export, and Images-to-PDF merging. |
| `LitePDF` | Native AppKit tabbed reader window, `InteractivePDFView`, `PageGridViewController`, sidebars, reading themes, history, preferences, and print support. |

[Architecture Plan](docs/architecture-plan.md) · [PDFKit Technical Exploration](docs/exploration-report.md) · [Benchmark & Interop Report](docs/benchmark-report.md)
