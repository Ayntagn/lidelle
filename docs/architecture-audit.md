# LiteEdit architecture audit and Phase 0 baseline

Source snapshot `0787bd0`, audited on 2026-11-30 against the [LiteEdit Modular IDE master plan](../../plan.md). The audit covers all 15 Swift files under `Sources/LiteEdit/`, `Package.swift`, `build.sh`, and `MEMORY.md`. Line numbers and counts in the audit refer to the source snapshot. Phase 0 adds a test target and two internal test seams for existing behavior.

## Source inventory

| File | Lines | Primary types | Responsibilities |
| --- | ---: | --- | --- |
| `Sources/LiteEdit/main.swift` | 9 | Top-level entry point | Configures `NSApplication.shared`, sets the icon, assigns the delegate and runs AppKit. |
| `Sources/LiteEdit/AppDelegate.swift` | 197 | `AppDelegate` | Owns the single window controller, handles launch, Finder opens and termination, wires menus and populates Open Recent. |
| `Sources/LiteEdit/MainWindowController.swift` | 607 | `MainWindowController` | Builds the window and split view, owns documents and active tab, routes actions, manages file dialogs, coordinates views and saves/restores sessions. |
| `Sources/LiteEdit/Document.swift` | 105 | `Document`, `Document.Language` | Reads and atomically writes UTF-8, tracks saved content, detects language by extension, and holds viewport state and attributed text storage. |
| `Sources/LiteEdit/EditorViewController.swift` | 385 | `EditorViewController`, `EditorViewControllerDelegate`, `FlippedView` | Configures TextKit 1, loads and edits the active document, schedules highlights, implements find/replace and Go to Line, and reports edits and cursor position. |
| `Sources/LiteEdit/EditorViewController+Shortcuts.swift` | 410 | `EditorShortcuts`, `EditorViewController` extensions | App-local event routing, move/delete/indent line commands, multi-selection editing, and manual undo. |
| `Sources/LiteEdit/SyntaxHighlighter.swift` | 236 | `SyntaxHighlighter` | Builds regex/color rules, expands requested ranges to lines, and applies foreground color and font directly to text storage. |
| `Sources/LiteEdit/LineNumberView.swift` | 89 | `LineNumberView` | Draws the gutter from visible TextKit line fragments, with one number per logical line and an active-line style. |
| `Sources/LiteEdit/SidebarViewController.swift` | 320 | `SidebarViewController`, `SidebarDelegate`, `FileItem`, `SidebarOutlineView` | Owns the project root and lazy directory tree, builds outline rows, routes open/reveal and invokes Finder. |
| `Sources/LiteEdit/QuickOpenPanel.swift` | 394 | `QuickOpenPanel`, `QuickOpenDelegate`, `QuickOpenRowView` | Recursively indexes the chosen root on demand, filters/ranks paths, and implements the floating picker and keyboard navigation. |
| `Sources/LiteEdit/TabBarView.swift` | 171 | `TabBarView`, `TabBarViewDelegate`, `TabItem` | Renders ordered tabs and dirty indicators, updates selection and titles, and reports clicks by array index. |
| `Sources/LiteEdit/FindBarView.swift` | 217 | `FindBarView`, `FindBarDelegate` | Owns the find/replace controls, case/regex switches and match label, and delegates search operations. |
| `Sources/LiteEdit/StatusBarView.swift` | 52 | `StatusBarView` | Displays line, column, language, and static UTF-8 and indentation labels. |
| `Sources/LiteEdit/Theme.swift` | 41 | `Theme` | Supplies the shared AppKit color palette and fonts for editor text and window chrome. |
| `Sources/LiteEdit/RecentItems.swift` | 48 | `RecentItems` | Persists bounded lists of file and folder paths in defaults and filters missing entries on read. |
| `Package.swift` | 13 | `Package` | Swift tools 5.9, macOS 13 minimum, one executable target named `LiteEdit`, zero package dependencies. |
| `build.sh` | 74 | Shell packaging script | Calls `swift build -c release`, packages the `.build/release/LiteEdit` binary and optional icon, and writes Launch Services metadata for `com.liteedit.app`. |
| `MEMORY.md` | 40 | Project history and decisions | Records TextKit 1, per-tab storage reuse, deferred restoration, highlighting behavior and previous releases. |

The snapshot contains 3,281 lines of Swift. The Phase 0 working tree contains 3,291 production Swift lines. The language enum has 20 values including plain text, with shared rule tables for C/C++ and JavaScript/TypeScript. Live code also clarifies two historical notes in `MEMORY.md`: the cutoff uses UTF-16 units, and restoring a saved nonzero scroll offset currently requests layout for the entire file.

## Dependency graph

Edges are source-level calls, ownership or type dependencies inside the single SwiftPM target. Dashed edges are callbacks or edit synchronization. Theme edges are grouped for readability.

```mermaid
flowchart TD
    Entry["main.swift"] --> App["AppDelegate"]
    App --> Window["MainWindowController"]
    App --> Shortcuts["EditorShortcuts and shortcut extension"]
    App --> Recents["RecentItems"]
    Window --> Editor["EditorViewController"]
    Window --> Document["Document and Language"]
    Window --> Sidebar["SidebarViewController / FileItem"]
    Window --> QuickOpen["QuickOpenPanel"]
    Window --> Tabs["TabBarView"]
    Window --> Find["FindBarView"]
    Window --> Status["StatusBarView"]
    Window --> Recents
    Editor -. "edit / cursor delegate" .-> Window
    Tabs -. "select / close index" .-> Window
    Sidebar -. "open URL" .-> Window
    QuickOpen -. "open / dismiss" .-> Window
    Find -. "search / replace / count" .-> Window
    Shortcuts --> Editor
    Shortcuts -. "manual edit and undo sync" .-> Document
    Editor --> Document
    Editor --> Syntax["SyntaxHighlighter"]
    Editor --> Gutter["LineNumberView"]
    Syntax --> Document
    Status --> Document
    Editor --> TextKit["TextKit 1 / NSTextStorage"]
    Shortcuts --> TextKit
    Syntax --> TextKit
    Gutter --> TextKit
    Document --> TextKit
    Document --> FileSystem["Filesystem"]
    Sidebar --> FileSystem
    QuickOpen --> FileSystem
    Window --> FileSystem
    Recents --> FileSystem
    Window --> Defaults["UserDefaults.standard / window autosave"]
    Recents --> Defaults
    Editor --> Theme["Theme"]
    Syntax --> Theme
    Window --> Theme
    Chrome["Sidebar / Quick Open / tabs / find / status / gutter"] --> Theme
```

`MainWindowController` is the composition point and the owner of mutable application state. Its callbacks make the views look independent, but the controller ties together filesystem work, document identity, tab order, focus, layout and persistence within the same action. `Document` and `SyntaxHighlighter` both depend on AppKit types, which prevents a Foundation-only Core from owning them as they stand. `StatusBarView` also exposes a document type just to render a language label. Explorer and Quick Open have no direct dependency on each other, yet the picker requires the explorer's root and carries a second copy of the traversal exclusions and icon mapping.

## Coupling hotspots

| Location in the snapshot | Current behavior and migration concern |
| --- | --- |
| [`MainWindowController`](../Sources/LiteEdit/MainWindowController.swift#L21), 21–28, 69–137, 186–355, 429–528 | Owns the document array and integer selection alongside view geometry. Menu, Finder and Quick Open use `openFile`; the sidebar also uses `openFileInCurrentTab` with separate reuse policy. Both branches repeat synchronous file open, recent updates, editor binding, sidebar reveal and tab/status updates. `newDocument` switches without explicitly saving outgoing viewport state. `tabBarDidCloseTab` assigns `curIdx` before prompting, so cancel can leave the index and editor on different documents. `closeCurrentTab` can remove a tab after a caught save failure or before async Save As finishes. Cover those paths before changing their ownership. |
| [`EditorViewController`](../Sources/LiteEdit/EditorViewController.swift#L135), 20–37, 41–107, 119–284, 288–384 | One controller owns TextKit setup, document binding, global per-language regex cache, viewport geometry, syntax scheduling, auto-indent, find, cursor status and document synchronization. `textDidChange` copies the current string into `Document.content`, checks dirty state, updates delegates, and synchronously highlights. `replaceAll` takes a separate whole-string path with manual document updates. The find bar's regex option reaches forward search only. |
| [`EditorViewController+Shortcuts`](../Sources/LiteEdit/EditorViewController+Shortcuts.swift#L16), 16–51, 79–154, 161–222, 235–346, 357–408 | Process-wide event monitors locate the editor via the first responder chain. Multi-edit state is keyed by editor object identity and outlives a document switch unless an input path exits it. Mouse-down clears only active flags. Batch edits and undo mutate storage directly and duplicate document state notifications. The next-run-loop selection write and undo callback refer to the reusable text view and current document. Neither captures and checks a document revision. |
| [`SyntaxHighlighter`](../Sources/LiteEdit/SyntaxHighlighter.swift#L10), 6–33, 100–105, 130–144, 231–234 | Compiles language regexes with line anchors and silently drops invalid patterns. Ordered matches write AppKit color attributes, so later rules override earlier ones. JSON's string rule recolors quoted keys, while the colon retains the key-rule color. Markdown's fence rule wins over emphasis only when the full fence matches in the range. The matcher stores no parser state and has no separate token or rendering interface. |
| [`Document`](../Sources/LiteEdit/Document.swift#L3), 3–47, 51–104 | Combines mutable source text, saved snapshot, file URL, language detection, cursor, scroll offset and `NSTextStorage`. `save(to:)` updates URL and language before the write succeeds. A successful Save As changes the model and status language; the editor's selected highlighter changes when `loadDoc` runs, so an already-bound document can retain the previous language's highlighter. Directly changing `content` does not update cached storage. |
| [`SidebarViewController`](../Sources/LiteEdit/SidebarViewController.swift#L7), 7–55, 147–185, 202–216, 256–319 | The outline owns workspace root and lazy, synchronous traversal state. Children are cached after first load, including failure, with no watcher or invalidation. `revealFile` checks string path prefixes, expands parents and suppresses a selection callback to avoid opening the same file again. Open behavior is conveyed as a URL plus `inNewTab` rather than a document-store operation. |
| [`QuickOpenPanel`](../Sources/LiteEdit/QuickOpenPanel.swift#L16), 16–23, 152–232, 246–292, 358–376 | Every show loads files by a synchronous recursive traversal and sorts the entire list. Every query lowercases paths, runs an ordered-character subsequence match and sorts survivors by filename substring, filename prefix and shorter relative path. Filesystem traversal, index, ranking and AppKit table state are private to the panel. Explorer and the picker both own exclusion rules and icon metadata, and neither uses project ignore files. |
| [`TabBarView`](../Sources/LiteEdit/TabBarView.swift#L46), 8–10, 46–69, 71–83, 94–169 | Projection of array indices, titles and dirty flags with five parallel subview arrays. Tab-count change rebuilds all tab subviews. Same-count changes refresh labels and appearance. A dirty edit updates one title, while selection walks all tab appearances. Fixed-width hit testing returns indices. A future document-store adapter needs stable document identity while preserving order and these update paths. |
| [Session persistence](../Sources/LiteEdit/MainWindowController.swift#L531), 142–181, 533–605 and [`AppDelegate`](../Sources/LiteEdit/AppDelegate.swift#L7), 7–32 | Launch shows the window and restores via real open operations. Termination saves state. `SessionFolder`, `SessionFiles`, `SessionActiveIndex`, `SessionCursors`, and `SessionWindowZoomed` are individual defaults keys. `MainWindow` frame uses AppKit autosave. Saved files omit untitled documents, restoration filters missing paths, and the saved index still refers to the original array. For example, active `A` in `[Untitled, A, B]` can restore as `B`. Sessions retain file URL and one UTF-16 caret per file, while dirty content, selections and scroll offsets live only in memory. Restore synchronously reads all restored files and creates storage as each is opened, reorders recents, then defers final cursor, reveal and zoom. |
| [`RecentItems`](../Sources/LiteEdit/RecentItems.swift), [`AppDelegate`](../Sources/LiteEdit/AppDelegate.swift#L118) and window open/save actions | `RecentFiles` and `RecentFolders` store path strings, deduplicate by exact path and cap writes at 15 and 5. A stale path is filtered at read time and can still occupy capacity in the persisted array. The new internal defaults parameter lets tests exercise the same code in isolated suites. The window session keys remain coupled to AppKit and sit outside these tests. |

## Text engine and coordinate risks

- **Storage and switching.** `NSTextView.scrollableTextView()` accesses `layoutManager` to select TextKit 1. The same editor and layout manager call `replaceTextStorage` for each tab. The first binding creates attributed storage with the current font, color and four-space tab interval. Revisiting a tab reuses attributed storage from the document. Storage reuse avoids recreating the attributed string, while layout invalidation, cursor restoration and scheduled highlighting can still do work. Every visited tab retains storage as well as current and saved strings. Profile multi-tab memory before changing retention or storage ownership.
- **Layout and restoration.** `saveCursorPosition` stores the primary caret and the clip-view origin. The normal deferred restore guards document object identity and clamps the upper bound of the caret against UTF-16 length. It forces layout up to the caret when scroll offset is zero and for the entire document when the saved scroll offset is nonzero. Restoring a deep location can therefore dominate an otherwise cheap storage swap. The snapshot does not clamp negative offsets or ensure that a persisted offset still lies on a character boundary after an external file change. The gutter walks logical lines from the beginning to the first visible fragment on each draw. Cursor status and Go to Line likewise scan from the start, so deep scrolling and editing can grow with the file prefix even when the syntax pass is viewport-sized.
- **Highlight scheduling.** After a storage swap, a main-queue task scheduled at 20 ms highlights the full file at or below 100,000 UTF-16 units and the visible glyph-derived character range above it. A bounds change schedules work at 30 ms and adds up to 3,000 UTF-16 units on each side. Normal edits immediately highlight the line containing the selection. Markdown edits use the visible range. Replace All uses the size cutoff. Each pass expands its requested range to whole logical lines, resets font/color and enumerates all language regexes over that range. Long lines can grow a nominal viewport into a large scan. Repeated scrolling also reapplies attributes to previously visited text. Viewport conversion uses scroll-view rects directly with the text container, so inset, wrapped fragments and first/last-line behavior need rendering coverage.
- **Context and regex boundaries.** Syntax rules have no state across a range boundary. Markdown fences, block comments, raw strings and Python triple quotes can begin or end outside a scroll or edit range. A line-local refresh may therefore lose valid styling or leave stale runs elsewhere after a delimiter edit. The batch shortcut path bypasses that refresh altogether. `highlight(_:in:)` expects a valid UTF-16 start and clamps only the end. An empty range at a line start can produce an empty effective range. A huge single line, dense matches and a pathological regex fixture deserve their own benchmarks.
- **Multi-cursor application.** Select All Occurrences finds non-overlapping UTF-16 ranges with `NSString`. Batch replacement sorts, merges overlapping or adjacent ranges, computes post-edit caret offsets from UTF-16 length deltas and mutates storage in reverse order. It updates the document and registers full-string undo directly because ordinary `didChangeText()` and highlighting can collapse multiple selections. Selection is applied again asynchronously. This leaves the range list, one active document, undo target and pending UI updates vulnerable to becoming misaligned across tab switches or undo. The batch undo closure has no inverse registration for redo and retains the pre-edit full string.
- **UTF-16, graphemes and line endings.** TextKit, regex, `NSString` and session cursor integers work in UTF-16. In `中🙂\r\n`, the Han character is one UTF-16 unit, the emoji is two, and CRLF is two, for five units total. Swift indexing advances over three extended grapheme clusters. The status column reports UTF-16 offset plus one, which can differ from both grapheme counts and visible CJK column widths. `replaceAll` bridges each range using `Range(_:in:)` and skips invalid conversions, but still returns the number of found ranges. Multi-cursor Backspace/Delete expand by one code unit, so they can split surrogate pairs, combining sequences, ZWJ emoji and CRLF. Move-line and indent commands mix `NSString.lineRange` with Swift LF suffix or containment checks. A CRLF grapheme can evade those checks, and delete-line can remove just the LF from a preceding CRLF. Auto-indent injects LF for Return. Go to Line and status line count LF, while the gutter uses `NSString.lineRange`, so lone CR or Unicode line separators can disagree. The byte-preservation test exercises `Document` I/O and a normal save, with GUI editing behavior still an integration test.
- **File and dirty-state cost.** Open performs full synchronous UTF-8 decode and save writes the full string atomically. The model compares current text with a saved string using Swift equality on every explicit dirty-state update. String equality treats canonically equivalent spellings as equal, so byte-only normalization changes may not set the dirty flag. On large files, edits can also incur string bridging, snapshot comparison and layout costs beyond the timing of the matcher.

## Phase 1 migration proposal

The delivery boundary is the Core refactor in the master plan. Keep the current TextKit 1 editor and regex renderer as the compatibility implementation while making their ownership explicit. Keep the macOS 13 deployment target and a single executable product.

| Target | SwiftPM dependency targets | Responsibility and visibility |
| --- | --- | --- |
| `LiteEditCore` | None | Foundation-only `Document`, `DocumentStore`, `WorkspaceService`, `CommandRegistry`, `EventBus`, `ModuleRegistry`, `EditorModule`, `ModuleContext`, and session/recents persistence. Share document/workspace IDs and snapshots, typed commands/events, and the narrow panel registration interface as `package` declarations. Keep path codecs, defaults keys, caches and mutable registry tables internal or private. |
| `LiteEditSyntax` | `LiteEditCore` | Foundation regex tables and range-based enumeration. Core provides the stable language ID. Keep regex definitions and precedence internal. Use a `package` enumeration API taking the text, language and UTF-16 range and yielding ordered `NSRange` and token-role pairs. |
| `LiteEditEditor` | `LiteEditCore`, `LiteEditSyntax` | Editor controller, shortcuts, gutter, TextKit 1 storage cache, coordinate conversion, decoration rendering and shared AppKit palette. Keep `NSTextView`, `NSTextStorage`, `NSLayoutManager`, undo internals and viewport work items internal. Share the editor view, document binding, commands, viewport snapshot/restore operations and app chrome palette with the app. |
| `LiteEditApp` (executable target), product `LiteEdit` | `LiteEditCore`, `LiteEditEditor` | Keep `main.swift`, `AppDelegate`, a thin `WindowCoordinator`, AppKit dialogs/layout/menu wiring, and the existing tab, find, status, Explorer and Quick Open views. These UI types stay internal. Place the feature views under `Sources/LiteEditApp/Features/` until independent feature targets have a consumer. |
| `CoreTests`, `EditorTests`, `SyntaxTests` | `LiteEditCore`; `LiteEditEditor` plus `LiteEditCore`; `LiteEditSyntax` plus `LiteEditCore`, respectively | Move the Phase 0 suites with ownership. Keep a thin `LiteEditTests` target against `LiteEditApp` when adding coordinator/launch integration tests. |

The Phase 1 target graph is `LiteEditApp → LiteEditEditor → LiteEditSyntax → LiteEditCore`, with direct Core edges from App and Editor. Swift 5.9 package access is sufficient for cross-target declarations. The package needs no public library products or exported Swift API. Map syntax roles to the existing `Theme` colors in `LiteEditEditor`. Preserve the initial attribute reset and apply matches in the current regex order through the enumeration callback. Keep syntax styles internal to Editor and share the palette values used by App chrome through package access.

1. **Extract Foundation data and persistence first.** Keep the current UTF-8 semantics, saved snapshot and language extension mapping in Core. Give documents and workspaces stable identities. Let `DocumentStore` own source text, saved snapshots and revisions and let the editor report edits against the bound document ID. Save from the latest store snapshot. Move cached attributed storage and scroll geometry to an editor-owned presentation cache keyed by document ID. Keep existing keys and on-disk path format readable. Introduce a Foundation session snapshot with selected document path/ID plus legacy index fallback. Characterize restore behavior for missing files and untitled entries before migrating the reader.
2. **Centralize window workflows.** Route file open, reuse, switch, save and close through `DocumentStore` with explicit open intent, current selection and typed results. Keep file dialogs, confirmation, first-responder restoration and layout on the main actor in `WindowCoordinator`. Give `WorkspaceService` ownership of the root and let Explorer and Quick Open consume it. Share traversal exclusions and path metadata when extracting the index. Preserve plain vs. Cmd-click, recent ordering, focus restoration and tab projection through the same UI entry points. Add session fixture tests and a window smoke pass before moving workflows.
3. **Add command, event and module seams.** Bind existing menus and key equivalents to `CommandRegistry`, retaining AppKit responder routing for system edit commands. Use typed `EventBus` events such as workspace opened, active document changed and document edited, with document IDs and revisions. Keep registration and delivery on the main actor. Give `ModuleRegistry` factory registration and idempotent activate/deactivate through the plan's `@MainActor EditorModule` interface. `ModuleContext` provides workspace, documents, commands, panel registration and events. Core has no imports of Editor, Git or LSP. Use direct request/response calls for editing and save flows where ordering is part of the result.
4. **Separate editor state from rendering.** Introduce the master plan's `EditorSurface` around TextKit 1 and `TextCoordinateMap` for UTF-16 offset/line/column conversions. Keep one-based UI line/column formatting explicit and use zero-based service coordinates. Define how CRLF and invalid surrogate boundaries are handled before one coordinate API is shared by editor, future parser and LSP. Version edits and guard deferred view work by document ID and revision. Add the `DecorationRenderer` seam with a regex compatibility adapter. Later sinks can carry diagnostics, semantic tokens and virtual inlay hints without inserting text into source storage.
5. **Verify the executable boundary.** Make the product explicit with `.executable(name: "LiteEdit", targets: ["LiteEditApp"])` so `build.sh` can still copy `.build/release/LiteEdit`. Keep the current bundle ID, icon path and minimum OS. Use ordinary SwiftPM targets linked into the executable. Check the bundle layout, Mach-O load dependencies and size after each move, and compare startup, idle memory, file open and edit/scroll against this baseline. Exercise real GUI tabs, deep cursor restore, Save As, undo, Unicode and CRLF. Track behavioral corrections separately from extracting their owners.

Git and Source Control belong to Phase 2, Tree-sitter and the incremental/layered renderer to Phase 3, and Go LSP to Phase 4. Later targets `LiteEditGit` and `LiteEditLSP` should consume Core services and own subprocess lifecycle, with feature UI on the app side. Lazy module activation defers allocations and subprocess launch. Static linking still includes reachable feature code in the executable, so check its size independently. Keep Git and `gopls` external and evaluate parser assets per language in the relevant later phase.

## Measured baseline

Measured on an Apple M5 MacBook Air with 24 GB RAM, macOS 27.0.1 (26A434), arm64 Apple Swift 6.4.2 from Xcode and the macOS 27.2 SDK. The package runs in Swift 5 language mode and the release Mach-O declares macOS 13.0 as its minimum.

### Build, packaging and GUI measurements

| Measurement | Result |
| --- | ---: |
| Original `0787bd0` release executable | 543,512 bytes |
| Phase 0 release executable | 542,920 bytes |
| Phase 0 app bundle, sum of regular file lengths | 771,444 bytes |
| Phase 0 app bundle, allocated size from `du -sk` | 760 KiB |
| Original clean-target release build, external wall time | 6.03 s |
| Phase 0 clean-target release build, external wall time | 5.39 s |
| `bash build.sh`, warm release build plus packaging, external wall time | 0.76 s |
| Empty-session time to visible window | Unavailable in the managed shell |
| Empty-session idle RSS | Unavailable in the managed shell |
| 100,000-line end-to-end GUI open | Unavailable in the managed shell |

Each build time is one `/usr/bin/time -p` sample. The release target outputs started empty, and both runs used a shared writable compiler module cache. SwiftPM reported 4.99 s for the original build and 4.82 s for the Phase 0 build. These samples establish build scale. Tool cache state and normal host variation can affect the difference.

The package still builds the executable product `LiteEdit` directly. `cmp` verified that `build.sh` copied the release binary byte for byte into `LiteEdit.app/Contents/MacOS/LiteEdit`. Both SHA-256 digests were `f941970dc3d4f34a6c3c186fe814bd595bd69a5c921d05caa44c0957497f4d8c`. The icon and plist are the only other regular files in the bundle. `plutil -lint` accepted the plist and `otool -L` listed system frameworks and Swift runtime libraries with no added third-party libraries.

An external cold-start probe used a scratch copy of the bundle with a unique preference domain. It could not read WindowServer's window list, and launching the scratch copy directly from the managed shell exited with status 134. A GUI run is still needed to capture startup, RSS and end-to-end open on this host. For a repeatable comparison in a desktop session, start from a fresh process and empty settings domain, measure to the first visible window, sample RSS two seconds after window appearance, and separately time the same 100,000-line fixture through the normal open action to its first visible highlighted viewport. Record the process and filesystem cache conditions used for that run. The README's idle-memory estimate is historical.

### Headless text and syntax timings

The release XCTest benchmarks use one warm-up and nine measured samples per operation, with monotonic elapsed time. File creation, test assertions and setup for each timed interval are outside that interval. Each file-open sample reads the same freshly written fixture, so its data is generally in the filesystem cache. The fixture is 100,000 Go lines, 2,500,000 bytes and 1,900,000 UTF-16 units, with CJK and emoji on every line.

| Operation | Median (ms) | Min (ms) | Max (ms) |
| --- | ---: | ---: | ---: |
| `Document.open`, file read + UTF-8 decode | 1.125 | 1.017 | 1.246 |
| Attributed `NSTextStorage` initialization | 3.087 | 3.039 | 3.258 |
| Buffered Go viewport syntax pass | 0.791 | 0.773 | 0.842 |

The viewport starts at line 50,001 and requests 40 ASCII/Unicode source lines plus 3,000 UTF-16 units of buffer on each side, for 6,760 UTF-16 units before whole-line expansion. The timed pass includes `beginEditing`, the regex and attribute updates, and `endEditing` on standalone storage. Its assertions check the visible tokens, both buffers and untouched distant text. TextKit glyph layout, display, app scheduling and subsequent attribute queries are outside this measurement.

Regex construction allocates a new `SyntaxHighlighter` and compiles its language rules after the warm-up. It measures the cost of construction in a warm process. The live editor caches instances by language. Full highlights use fresh 200-line attributed storage per sample.

| Language | Fixture length (UTF-16) | Regex construction median [min–max] (ms) | 200-line highlight median [min–max] (ms) |
| --- | ---: | ---: | ---: |
| Go | 3,800 | 0.042 [0.040–0.054] | 1.414 [1.384–1.448] |
| Swift | 5,400 | 0.048 [0.046–0.069] | 1.840 [1.825–1.859] |
| Markdown | 4,800 | 0.047 [0.046–0.054] | 1.303 [1.294–1.316] |
| JSON | 7,000 | 0.025 [0.025–0.028] | 1.615 [1.596–1.632] |
| Rust | 5,200 | 0.042 [0.042–0.044] | 1.618 [1.593–1.627] |
| Python | 4,200 | 0.046 [0.046–0.049] | 1.546 [1.535–1.589] |

The debug run measured medians of 1.134 ms for `Document.open`, 3.099 ms for storage initialization and 0.788 ms for the buffered Go pass. Performance tests assert functional behavior and print timings. They apply no machine-specific time limit.

### Verification and reproduction

On a Mac with full Xcode selected for XCTest, run these commands from the repository root.

```bash
swift test
swift test -c release --filter PerformanceBaselineTests
swift build -c release
bash build.sh
cmp .build/release/LiteEdit LiteEdit.app/Contents/MacOS/LiteEdit
```

- `swift test` ran 21 XCTest cases with 0 failures in 0.594 s. The newer SwiftPM runner also emitted a separate Swift Testing summary with zero cases because the suite uses XCTest.
- The optimized filtered run executed 2 benchmark cases with 0 failures in 0.563 s. The benchmark test build used a separate scratch directory from the packaged executable.
- Tests cover exact UTF-8 bytes through save and reopen, dirty and failed-save behavior, extension aliases, CRLF/empty/trailing-line navigation, six syntax rule sets and partial-range attributes, and recents persistence with isolated defaults suites cleaned in teardown. Window session and Quick Open UI paths were audited in source.
- The managed shell denied writes to the default SwiftPM and Clang caches and rejected SwiftPM's nested `sandbox-exec`. The Xcode toolchain's default Swift Build backend also hit `Operation not permitted` during `dsymutil`. Verification used full Xcode, explicit SDK and writable module/cache/config/security directories, `--disable-sandbox` for SwiftPM's nested subprocess sandbox, and `--build-system native`. SwiftPM warned that the native backend is deprecated. The successful builds emitted no Swift source warnings. An ignored local command wrapper reused the same flags when `build.sh` invoked SwiftPM.
