# macOS PDF reader and editor feasibility

**Use Swift + AppKit + PDFKit, with Core Graphics and Image I/O for export.** On this arm64 Mac, the 1,000-page bilingual PDF opened in 9.1 ms and rendered its first page in 6.4 ms. The release app bundle contained 65,968 bytes. The biggest implementation risk is saving edits. PDFKit reported success while dropping an entire bookmark tree. A staged save recovered the tree, exact note text and annotation IDs using public APIs.

The test machine was a MacBook Air with an Apple M5 and 24 GB of RAM, running macOS 27.0.1 (26A434), Apple Swift 6.4, Go 1.26.3 and Rust 1.95.0. PDFKit and an offscreen `PDFView` reopened the fixtures. PyMuPDF 1.27.2.3 inspected the underlying PDF objects and Poppler 26.06.0 independently rendered them. Interactive Preview, the packaged app’s first window, and system clipboard transfer remain unverified. All code, PDFs and logs are in [/tmp/pdf_spike](/tmp/pdf_spike).

## Architecture comparison

| Stack | Bundle, startup and memory evidence | CJK, outlines and annotations | Maintenance and packaging |
|---|---|---|---|
| **A. Swift + AppKit + PDFKit** | 63,136-byte arm64 executable. Fresh-process launch through a headless Quartz document check took 6.05 ms. The three PDFKit workloads peaked at 19.8–188.7 MiB. | Native text selection, navigation, editable annotations and nested outlines passed the tests below with save workarounds. | One SwiftPM executable, system frameworks, a plist and signing. Smallest integration surface for this macOS target. |
| **B. Rust + egui/Slint + PDFium/hayro** | UI backend and engine ship with the app. Bundle size, first window and RSS depend on the renderer. No comparable Rust build was measured. | PDFium exposes text geometry and annotation APIs. Its public bookmark API covers traversal and destinations. Budget a separate writing path for tree edits. Hayro’s reader and renderer also need an editing layer. Both UI choices need selection, hit testing and clipboard integration. | Own the UI-to-page transforms, edit fidelity and engine updates. Native PDFium adds an architecture-specific library to package and sign. Hayro can be linked as Rust code. |
| **C. Go + PDFKit or go-pdfium** | Go/PDFKit uses the system engine plus the Go runtime. A stripped go-pdfium **WASM** worker measured 12,083,378 bytes, 1,154 ms median engine initialization and 290.2 MiB median peak RSS. Native Go/PDFKit and native PDFium startup/RSS were unmeasured. | The Go PDFKit binding exposes `PDFView` and editable `PDFOutline`. Expect the same framework save behavior. The PDFium route needs a selection UI and an outline writer. | Go/PDFKit adds an Objective-C bridge and AppKit lifecycle management. go-pdfium offers native or embedded WASM execution. The measured worker embedded its engine and opened the text fixture in 0.81 ms after initialization. |

The Go comparison used the locally cached go-pdfium v1.20.2, one WASM worker and three fresh processes, reading and counting 1,000 pages. It measures the cost of that particular backend. Upstream interfaces informed the other comparisons. Hayro’s internal writing crate converts pages to pages or XObjects. [Apple PDFKit](https://developer.apple.com/documentation/pdfkit) · [PDFium bookmarks](https://pdfium.googlesource.com/pdfium/+/refs/heads/main/public/fpdf_doc.h) · [PDFium annotations](https://pdfium.googlesource.com/pdfium/+/refs/heads/main/public/fpdf_annot.h) · [hayro](https://github.com/LaurenzV/hayro) · [hayro-write](https://github.com/LaurenzV/hayro/tree/main/hayro-write) · [egui](https://github.com/emilk/egui) · [Slint backends](https://docs.slint.dev/latest/docs/slint/guide/backends-and-renderers/backends_and_renderers/) · [Go PDFKit API](https://pkg.go.dev/github.com/tmc/apple/pdfkit) · [go-pdfium](https://github.com/klippa-app/go-pdfium) · [Go worker measurements](/tmp/pdf_spike/go-wasm.log)

## A. Open, first page and thumbnails

Medians of five fresh processes per fixture, interleaved on the same machine. The filesystem cache was warm. Open times cover `PDFDocument(url:)`. First paint includes page lookup, a white 1,224 × 1,584 bitmap, PDFKit drawing, a flush and a nonblank pixel check. A serial background queue opened its own document, then timed pages 1–50 at 153 × 198 pixels, retaining the eight most recent images. Resident snapshots used `mach_task_basic_info` and peaks used Darwin `ru_maxrss`. Idle RSS was 6.84 MiB.

| Fixture | File bytes | Open ms | First paint ms | 50 thumbs ms | RSS after open → batch, MiB | Peak MiB |
|---|---:|---:|---:|---:|---:|---:|
| 1,000 text pages, English and Chinese headings and body | 2,232,680 | 9.07 | 6.37 | 16.31 | 11.78 → 24.95 | 25.11 |
| 60 raster pages, 60 distinct 1,536 × 2,048 JPEGs | 78,406,649 | 9.22 | 30.66 | 584.15 | 11.39 → 188.42 | 188.73 |
| 50 vector pages, 1,400 stroked Bézier paths per page | 1,918,894 | 8.61 | 12.52 | 141.39 | 11.42 → 17.72 | 19.77 |

The eight retained thumbnails accounted for **1,013,760 bytes**. On the raster fixture, reopening the worker document every eight pages brought median peak RSS to **61.64 MiB** and batch time to **580.42 ms** across three more runs. A separate 512 KiB LRU trace jumped to page 1,000 and revisited earlier pages. Ten requests triggered seven renders and three hits, peaking at 506,880 cached bytes. Bound both the image cache and the lifetime of the decoder document. Visible scrolling frame times still need a windowed test. [Benchmark samples](/tmp/pdf_spike/bench.log) · [Worker recycling samples](/tmp/pdf_spike/bench-recycle.log) · [LRU trace](/tmp/pdf_spike/lru.log)

## B. Bookmark tree and navigation

The fixture contained five nodes across three levels, including a destinationless folder. Exact labels, sibling order, disclosure on branches, target page objects and fractional destination points survived the successful save. The deepest leaf pointed to page 4 at (85.75, 421.25). An offscreen `PDFView` followed it to page 4. An independent reader recovered the same hierarchy and destinations.

| Operation on a file-backed document | Ordinary `write(to:)` after reopening | After appending and removing one temporary page before writing |
|---|---|---|
| Create five nodes | 0 nodes | 5 nodes, exact match |
| Detach, reparent and rename a leaf, delete its former parent, reorder siblings | Original 5 nodes | Edited 4 nodes, exact match |
| Clear with `outlineRoot = nil` | Original 5 nodes | Original 5 nodes |
| Assign a fresh empty root, or remove every root child | Original 5 nodes | 0 nodes |

Attaching the root last, adding a note, rotating a page and exchanging a page with itself all failed as fixes. Exchanging **two distinct pages twice** worked. Appending and removing a temporary page also worked on a single-page PDF, preserving its text and nine annotations through create, mutate and clear. Use this workaround on a save worker’s document. Use a fresh empty root for clear. Track disclosure on branches only. A former parent that became a leaf reopened closed. [Outline control](/tmp/pdf_spike/check-create-late-plain.log) · [Mutation](/tmp/pdf_spike/check-mutate-touch.log) · [Single-page assertions](/tmp/pdf_spike/single.log)

## C. Annotations, text and page edits

**All nine requested subtypes passed** the final disk round-trip. The verifier checked type, bounds, RGBA, Unicode contents, applicable quad points and ink paths, arrow endpoints and ending style, and the standard annotation ID (`/NM`). Geometry tolerance was 0.01 pt and color tolerance was 1/255. Each of the three markup types covered two actual selection lines. Poppler rendered each annotation in isolation against the same page with annotations hidden. All nine changed pixels inside the intended bounds. Both lines changed for every markup. [Field and pixel checks](/tmp/pdf_spike/ann-verify.log) · [Combined outline and annotation assertions](/tmp/pdf_spike/integrated.log)

| Observed behavior | Implementation consequence |
|---|---|
| PDFKit quad points are relative to the annotation bounds. Passing page coordinates produced a first highlight point at (84, 1357.88) on a 792-pt page. Local input produced the intended (42, 697.44) in the file. | Group the selection by page, obtain each line’s bounds, subtract the union’s origin and emit top-left, top-right, bottom-left, bottom-right for each line. |
| Line and ink coordinates are also local. Two four-vertex ink strokes and a closed arrow survived. A cubic ink segment reopened as a straight segment between its endpoints. | Convert drawing input to local points. Flatten curved strokes before adding them. At 0.25-pt flatness, both 18-element paths survived. |
| An ordinary save wrote all nine slash-prefixed comments as PDF names. PDFKit reopened their contents as nil. FreeText’s default appearance (`/DA`) could also become a name. Poppler displayed the saved appearance but warned. | The page-tree workaround wrote correct strings for both fields. This path dropped all nine `/NM` IDs. Reopening the staged file, reapplying the IDs, then writing a second sibling preserved all nine IDs, slash-prefixed comments, geometry and the bookmark. Poppler rendered that file without a warning. |
| PDFKit reported `hasAppearanceStream == false` for all three markups. The files contained nonempty `/AP/N` streams for all nine subtypes. A sticky note could expose a companion `Popup`. | Verify the actual appearance and a rendered region. Group a popup with its note in the inspector. Editing a reopened square’s color changed all 954 tested border pixels to blue. |
| Feeding offsets from `page.string` directly to `characterBounds(at:)` misplaced drag endpoints on later lines. | Use `PDFSelection` ranges and bounds. Selection-based endpoints reproduced Chinese, Japanese, Korean, Latin and the exact two-line mixed passage. The 54-byte mixed string survived an in-process pasteboard-item copy. The system pasteboard rejected a private-board transfer here. |

Full-document searches for **中文导航** and **Latin copy** each returned the exact text on all 1,000 expected pages. Forward and backward navigation returned to the original result. The first search took 566 ms and the second took 8.3 ms on the same document. An offscreen `PDFView` jumped to search result page 2 and selected the phrase. The corpus covers horizontal text with extractable glyphs. [Selection and search results](/tmp/pdf_spike/text-search.log) · [Four-script fixture](/tmp/pdf_spike/text-scripts.log) · [PDFView navigation](/tmp/pdf_spike/offscreen.log)

Rotate, delete, reorder and insert from a second PDF produced chapter order **3, 1, 4, 2, 5**. The rotated chapter kept its nine annotations and bookmark point. Extracting chapters 1 and 2 preserved their order and the first page’s rotation and annotations. A note ID sent the offscreen view from page 4 to its rectangle on page 1. Hit-testing that rectangle returned the same ID to the inspector. Two undos and two redos reversed and reapplied a note edit and deletion. The deleted ID stayed absent on reopen. [Page assertions](/tmp/pdf_spike/ops-pages.log) · [Undo assertions](/tmp/pdf_spike/ops-undo.log) · [Inspector navigation](/tmp/pdf_spike/inspector.log)

## D. Background conversion

A dedicated serial worker asserted it was off the main thread. It exported only pages 2–4 at 72 and 144 DPI. All **36 files** decoded at the requested dimensions and DPI. A second fixture with a nonzero crop origin and 90° rotation yielded 1,340 × 960 pixels at 144 DPI. Its dark-content bounds matched Poppler’s to within one pixel.

| Input | 72 DPI PNG / JPEG, pages/s | 144 DPI PNG / JPEG, pages/s | JPEG vs lossless PNG, PSNR |
|---|---:|---:|---:|
| Bilingual text | 84.8 / 249.9 | 30.4 / 127.0 | 48.9–50.7 dB |
| Raster | 26.4 / 48.3 | 9.3 / 20.3 | 33.4–37.0 dB |
| Vector | 46.0 / 101.1 | 15.8 / 42.7 | 30.3–32.1 dB |

Times include drawing, encoding and writing, one batch of three per setting. JPEG quality was 0.85. A PNG and a JPEG also combined into a two-page PDF. [Export timings](/tmp/pdf_spike/images.log) · [Decoded output checks](/tmp/pdf_spike/conversion-verify.log)

TXT, Markdown and HTML preserved all 130 lines across five pages, including Chinese, literal Markdown punctuation and escaped HTML characters. Headings came from the first line of each synthetic page. For DOCX, AppKit’s `NSAttributedString.DocumentType.officeOpenXML` produced **4,196 bytes, eight ZIP members**. A pure-Swift stored-ZIP writer produced **16,461 bytes, three members**. Both passed ZIP CRC and XML checks. `[Content_Types].xml` declared the Word main part, `_rels/.rels` resolved to `word/document.xml`, and its 130 lines matched the source exactly. Use the system writer for reflowed text. Treat complex reading order and original page layout as separate acceptance tests. The raster corpus contained zero embedded text.

## E. SwiftPM bundle and desktop checks

`swift build -c release` built the AppKit + PDFKit executable using the Command Line Tools. The default dSYM step hit a sandbox permission error. The build succeeded with `-debug-info-format none`. The bundle used `Contents/Info.plist`, `Contents/MacOS/ReaderProbe` and an ad-hoc signature. `plutil -lint`, `file` and `codesign --verify --strict` passed. `otool -L` listed system libraries and frameworks. The bundled executable verified its bundle ID, five pages and a Quartz outline in five fresh processes (5.48–9.15 ms, warm filesystem). [Build log](/tmp/pdf_spike/build-final.log) · [Packaged executable timings](/tmp/pdf_spike/packaging.log)

**Desktop acceptance is open.** LaunchServices returned `-10827` for both Preview and the bundle. Direct GUI startup stopped during application registration, and Computer Use did not have access to either app. The remaining desktop checks are opening the bundle, following the saved three-level tree in Preview, copying to another application and measuring visible scrolling.

## Proposed SwiftPM targets

| Target | Responsibility and dependencies |
|---|---|
| `ReaderCore` | Foundation value types shared by all targets. `PageID`, `OutlineNode`, `PageAnchor` (page ID, PDF-space point, optional zoom), `AnnotationRecord` (ID, geometry, style, text), `SearchHit`, and revisioned edit commands with inverses. |
| `PDFKitEngine` → `ReaderCore` | Read and apply outlines, annotations and page edits. Convert page coordinates and IDs. Map existing outline actions and preserve destinationless folders. Own each PDFKit object on its creating executor. |
| `DocumentStore` → `PDFKitEngine` | Serialize save jobs per document. Own immutable base revisions, replay edit commands on a worker, stage, independently reopen, validate and publish Save or Save As. |
| `ThumbnailPipeline` → `PDFKitEngine` | One serial renderer per active document, short-lived decoder documents, cancellable visible-range prefetch and a byte-costed LRU keyed by revision, page ID, rotation, box and pixel size. |
| `Conversion` → `PDFKitEngine` | Background range/DPI jobs using independent snapshots, PDFKit, Core Graphics, Image I/O and the native DOCX writer. Report progress per page and discard partial output on cancellation. |
| `ReaderApp` executable → the above targets | `@MainActor` AppKit window, `PDFView`, editable `NSOutlineView`, reusable thumbnail cells, annotation inspector and `UndoManager`. Use one selected annotation ID for canvas-to-sidebar and sidebar-to-page navigation. |

Register one undo group per user gesture. Store page IDs and before/after values so page reorder and index shifts preserve the target. For bookmark dragging, reject cycles and retain the moving node while detaching and reinserting it. Undoing a page deletion restores the page and its affected destinations. Search, thumbnails, conversion and save each open the same immutable revision on their own serial worker. Return value data or rendered pixels to the main actor and discard stale revisions.

**Save protocol.** Capture a revision and its edit journal. On a worker, write a sibling on the destination volume. For outline changes or the affected text fields, use the structural write above, then restore IDs on a reopened sibling when needed. The spike identified its nine unique annotations by subtype. Production needs page ID, annotation order and geometry/content matching, with validation for duplicate or ambiguous matches. Verify page order, tree, destinations, touched annotations, existing IDs and typed fields. Synchronize the validated file, coordinate replacement with `NSDocument`, and mark only the captured revision saved after publication.

A direct same-URL write changed the inode and an open descriptor still read the original bytes on this OS. The explicit sibling protocol also passed an injected bad-file rejection, preserved the source hash on Save As, and published a complete new file by same-volume rename. Single saves of a note versus a note plus outline took **15 / 309 ms** on text, **143 / 1,248 ms** on raster and **5 / 197 ms** on vector. These timings support keeping serialization off the UI thread. [Save assertions](/tmp/pdf_spike/ops-save.log) · [Save timings](/tmp/pdf_spike/save-cost.log)

## Replaying the spikes

The following commands exercised the measured paths.

```sh
cd /tmp/pdf_spike
./bench text.pdf
./outline mutate out-create-late-shuffle.pdf touch
./ann slashfullTree && ./finalize combined && ./ann inspect
python3 verify_integrated.py
./convert images raster 144 2 4 png
./convert reflow && python3 verify_convert.py
bundle/ReaderProbe.app/Contents/MacOS/ReaderProbe --probe-document
./replay.zsh --check
```

Swift CLI probes were compiled with `swiftc -O -module-cache-path cache`. The SwiftPM package and the stripped Go worker have their own build commands. Negative controls intentionally record a failed assertion. [Reproduction commands and local checks](/tmp/pdf_spike/replay.zsh) · [Verification output](/tmp/pdf_spike/check-all.log)

