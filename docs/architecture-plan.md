# LitePDF Architecture & Engineering Plan

Based on [craft.md](../craft.md) and the empirical verification in [exploration-report.md](exploration-report.md), **LitePDF** is a lightweight, high-performance native macOS PDF reader and editor built with **Swift 6 + AppKit + PDFKit + CoreGraphics + ImageIO** (zero third-party dependencies, zero Electron/WebView).

## Design Principles
1. **Ultra-Lightweight**: Single SwiftPM workspace producing a self-contained arm64 `.app` bundle (~1–3 MB), instant cold launch, zero bundled browser or heavy conversion runtimes.
2. **Bounded Memory & Non-Blocking UI**: All thumbnail rendering, search, document saving, and format conversion execute off the main actor. Thumbnail workers recycle their private `PDFDocument` every 8 pages and enforce a byte-costed LRU cache.
3. **Zero Silent Data Loss**: Every save goes through the verified **Two-Stage Sibling Save Protocol** (handling macOS PDFKit's outline drop quirk, slash-prefixed string quirk, and `/NM` ID preservation) followed by independent reopen verification before atomic file replacement.
4. **Standard PDF Interoperability**: Tree bookmarks are written to standard PDF `/Outlines`; markups, notes, FreeText, shapes, and flattened ink strokes are written as standard PDF Annotations readable by Preview, Skim, Poppler, and PyMuPDF.

## SwiftPM Package Layout
```
Package.swift
Sources/
  ReaderCore/          # Pure Foundation Sendable models, OutlineNode tree, AnnotationRecord, PageID, EditCommand, PageRangeParser
  PDFKitEngine/        # PDFOutlineCodec, PDFAnnotationCodec, PDFSelectionHelper, PDFPageMutator
  DocumentStore/       # DocumentSession, Undo/Redo journal, AtomicSaveWorker (two-stage verified save)
  ThumbnailPipeline/   # ByteCostedLRUCache, ThumbnailWorker (8-page decoder recycle + cancellable prefetch)
  Conversion/          # ConversionWorker (PNG/JPEG, TXT/MD/HTML, native DOCX + fallback ZIP writer, Images -> PDF)
  LitePDF/             # @MainActor AppKit desktop app (Window, Toolbar, SplitView, InteractivePDFView, Sidebars, Export Sheet)
Tests/
  ReaderCoreTests/
  PDFKitEngineTests/
  DocumentStoreTests/
  ThumbnailPipelineTests/
  ConversionTests/
scripts/
  build_app.sh         # Release arm64 build + .app bundle + Info.plist + generated .icns + ad-hoc codesign + verify
```

## Critical PDFKit Invariants (Proven in Exploration)
- **Outline Persistence**: On the save worker, perform structural rewrite (append & remove 1 temporary `PDFPage`) before `write(to:)` whenever outlines or slash-prefixed/FreeText strings are modified. Clear outlines by setting a fresh empty `PDFOutline()`, never `nil`.
- **Annotation IDs & Slash-Prefixed Comments**: When the structural rewrite runs, reopen the staged sibling file, restore `/NM` IDs by matching `(pageIndex, subtype, bounds, order)`, write a second sibling, verify by reopening, then atomically replace target.
- **Local Geometry**:
  - Highlight/Underline/StrikeOut `quadrilateralPoints` must be local to `annotation.bounds.origin` (TL, TR, BL, BR per selection line).
  - `Line`/`Arrow` endpoints and `Ink` `NSBezierPath` points must be local to `annotation.bounds.origin`.
  - Curved `Ink` paths must be flattened (`<= 0.25 pt`) before attaching to `PDFAnnotation`.
  - Companion `Popup` annotations are grouped with their parent `Text` sticky note.
- **Selection Geometry**: Use `PDFSelection.selectionsByLine()` and `bounds(for:)`, never `page.string` offsets into `characterBounds(at:)`.

## Phased Delivery Plan
- **Phase 1 (Done)**: Exploration & empirical PDFKit verification (`docs/exploration-report.md`).
- **Phase 2 (Task 02)**: Core package scaffold (`ReaderCore`, `PDFKitEngine`, `DocumentStore`, `ThumbnailPipeline`), AppKit viewer shell (`LitePDF`), Thumbnail sidebar + Search sidebar, and comprehensive core tests.
- **Phase 3 (Task 03)**: Custom Tree Bookmarks sidebar (full CRUD, folders, drag-reparenting, indent/outdent, outline round-trip) + full interactive native PDF Annotations (markups, sticky notes, FreeText, shapes, arrow, freehand ink, selection/move/edit/delete, bidirectional Annotation Inspector, Undo/Redo).
- **Phase 4 (Task 04)**: Decoupled `Conversion` engine & Export UI sheet (PNG/JPEG, TXT/MD/HTML, DOCX, Images→PDF), complete Page Management UI (rotate/delete/reorder/insert/extract), and `scripts/build_app.sh` producing signed `dist/LitePDF.app`.
- **Phase 5 (Task 05)**: Full benchmark suite, external Poppler/PyMuPDF compatibility verification, hardening, and final `README.md`.
