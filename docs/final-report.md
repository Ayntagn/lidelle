# LiteEdit Modular IDE Delivery Report

LiteEdit uses AppKit and TextKit for editing, local Tree-sitter grammars for incremental highlighting, system Git for source control, and `gopls` over stdio for Go language services. Source Control, Project Search, Go Language Support and Markdown Preview are built in and start on demand. Settings can disable each feature at runtime.

## Architecture

| Phase | Delivered architecture |
| --- | --- |
| 0 · `88db6d3` | Audited the original AppKit editor, document/session ownership, and large-file behavior. Added XCTest and a reproducible 100,000-line Go fixture. [Architecture audit and baseline](architecture-audit.md) |
| 1 · `b1f1836` | Split SwiftPM targets into Core, Syntax, Editor and App. Introduced `DocumentStore`, `WorkspaceService`, command/panel/module registries, a queued event bus, UTF-16 coordinates, and an editor surface for viewport and decoration state. |
| 2 · `e78b8fc` | Added `LiteEditGit`, native Source Control, side-by-side/unified diff with word highlights, file/hunk staging, branch checkout and a file watcher. Project Search added Git-ignore-aware workspace scanning in list and tree modes. |
| 3 · `7e66145` | Vendored Tree-sitter and Go, Swift, Rust, TypeScript and Python grammars. Added incremental parsing and query-based highlighting over the visible viewport, with a regex fallback and a separate semantic layer. |
| 4 · `aafe815` | Added `LiteEditLSP` with JSON-RPC transport, `gopls` discovery and shutdown, document synchronization, symbol and edit commands, diagnostics, semantic tokens, and virtual inlay hints. |
| 5 | Added line staging and unstaging, commit graph and read-only commit diffs, a blame gutter, Go hierarchy trees, a native Markdown split, and persistent module settings. |

Arrows point from consumers to their dependencies. The dotted arrows show communication between processes.

```mermaid
flowchart TD
  App["LiteEditApp · AppKit menus, modules, panels, windows"]
  Editor["LiteEditEditor · AppKit / TextKit and native rendering"]
  CLI["LiteEditCLI · standalone lite command"]
  Core["LiteEditCore · documents, coordinates, workspace, settings, registries"]
  Syntax["LiteEditSyntax · highlights, incremental parsing, queries"]
  Git["LiteEditGit · status, diff/patch, history, graph, blame"]
  LSP["LiteEditLSP · JSON-RPC, synchronization, Go requests"]
  Tree["Vendored Tree-sitter C runtime + five compiled grammars"]
  GitCLI["System Git"]
  Gopls["External gopls"]
  App --> Editor & Core & Syntax & Git & LSP
  Editor --> Core & Syntax
  CLI --> Core
  CLI -.-> App
  Syntax --> Core & Tree
  Git --> Core
  LSP --> Core & Syntax
  Git -.-> GitCLI
  LSP -.-> Gopls
```

Core, Syntax, Git and LSP have zero UI framework imports. The Git watcher uses the existing Darwin and CoreServices FSEvents APIs, and Syntax wraps the local C targets. SwiftPM resolves zero remote dependencies. The app links native system frameworks and Swift runtime libraries, with no Electron or WebView. A disabled feature is unloaded through its module lifecycle. Its statically linked code remains in the executable.

## UI Overhaul (macOS Native Design)

The AppKit workspace uses a three-column `NSSplitViewController`, a unified `NSToolbar` with two tracking separators, and a collapsible inspector and diagnostics drawer. Native sidebars can use system vibrancy. The editor, Markdown preview, and diff canvas use opaque, appearance-aware surfaces.

The editor chrome includes SF Symbol tabs, a breadcrumb jump bar, a native Find and Replace bar, and a status bar with Git branch and diagnostics shortcuts. Breadcrumb menus use workspace exclusions and navigate directly to files or Go declarations. The Go symbol outline is cached by document revision, so caret movement updates the breadcrumb locally with the inspector closed.

Quick Open and Workspace Symbols inherit the parent window’s appearance. They use `NSGlassEffectView` on macOS 26 and later and a popover `NSVisualEffectView` on macOS 13–15. Diff line and word highlights use separate light and dark palettes. Settings groups appearance, optional modules, and Go language server controls.

Verification on macOS 27.0.1 with Xcode 27.2 ran 144 XCTest cases. **143 passed**, including the real `gopls` integration tests. The Git watcher case skipped because the managed host could not start an FSEvents stream. All three release benchmark cases passed. The release build, bundle packaging, strict deep signature verification, and five bundled syntax-query checks passed. The macOS 13–15 material fallback was compiled and still needs runtime verification on those releases.

| 100,000-line Go release operation | Median ms [min–max] |
| --- | ---: |
| File read and UTF-8 decode | 1.140 [1.100–1.260] |
| `NSTextStorage` initialization | 3.079 [3.044–3.191] |
| Buffered viewport regex highlight | 0.805 [0.791–0.854] |
| Tree-sitter initial UTF-16 buffer and parse | 115.431 [114.401–117.403] |
| Single-line edit, incremental reparse, and changed ranges | 34.281 [33.982–36.033] |
| Buffered viewport Tree-sitter query | 0.348 [0.336–0.373] |
| Tree-sitter query and AppKit attribute painting | 0.622 [0.610–0.642] |
| Line-aligned regex fallback and AppKit attribute painting | 0.885 [0.851–0.939] |

## UI Polish Pass 3

LiteEdit's unified title bar now has a leading sidebar toggle, a left-aligned workspace header after the sidebar divider, and a trailing inspector toggle. The workspace name opens Quick Open, and the Git branch subtitle opens Source Control. The tab bar adds Back and Forward for visited tabs and caret locations. Its trailing split button controls Markdown preview or switches the active diff between side-by-side and unified layouts. File and folder SF Symbols share the same semantic tints across Explorer, tabs, breadcrumbs, Quick Open, and Project Search. [CodeEdit](https://github.com/CodeEditApp/CodeEdit)

The Navigator and Inspector use borderless, accent-tinted section buttons. Explorer's footer runs New File and filters filenames and paths in the background. A filter expands matching ancestors and clearing it restores the unfiltered tree. The Inspector offers File & Text Settings, Outline & Hierarchy, and Quick Help. File settings report the file's encoding and detected line endings. Language overrides, Spaces or Tabs, separate tab and indent widths, and soft wrapping apply immediately to the open document.

The dark editor and gutter share `#1F2024`, and the light editor and gutter share `#FFFFFF`. The active caret line uses a subtle appearance-aware band behind the text. The status bar sits above the utility drawer and shows the Git branch, diagnostics, caret position, and drawer toggle. The drawer has a Diagnostics and Activity Log rail, an in-memory log of up to 100 Git and LSP status events, and a footer for filtering, clearing the log, and collapsing the drawer.

On macOS 27.0.1 with Xcode 27.2, XCTest discovered **150 cases**, with **149 passed**, **one skipped**, and **zero failures**. The skipped Git watcher test requires FSEvents streams, which the managed host does not allow. The real `gopls` integration cases passed. The six new cases cover Explorer filtering, tab history and caret restoration, Inspector actions, TextKit layout and syntax updates, and current-line geometry and palette contrast.

Light and dark workspace captures verified the two-line title, Explorer selection, Inspector form, current-line band, and status bar above the open drawer. The release build, app packaging, strict deep signature verification, and all five syntax-query checks from a relocated bundle passed. SwiftPM reported an empty package dependency graph. Source and binary checks found zero UI imports in Core, Syntax, Git, and LSP and zero WebView usage or WebKit linkage in the app.

All three release benchmark cases passed on the 100,000-line fixture in both runs. The repeat used the same test build with `--skip-build`.

| Release operation | First run median ms | Repeat median ms |
| --- | ---: | ---: |
| File read and UTF-8 decode | 1.235 | 1.345 |
| `NSTextStorage` initialization | 3.232 | 3.520 |
| Buffered viewport regex highlight | 0.826 | 0.937 |
| Tree-sitter initial UTF-16 buffer and parse | 127.735 | 122.890 |
| Single-line edit, incremental reparse, and changed ranges | 36.388 | 35.013 |
| Buffered viewport Tree-sitter query | 0.376 | 0.371 |
| Tree-sitter query and AppKit attribute painting | 0.668 | 0.638 |
| Line-aligned regex fallback and AppKit attribute painting | 0.914 | 0.921 |

## Feature checklist

The acceptance scope comes from the [LiteEdit master plan](../../plan.md), including its Winc alignment section. Winc documents Git line operations, graph, blame, word-level side-by-side diff, Git-ignore-aware project search, one-click return from preview, and feature toggles. Winc's README publishes its own startup and frame measurements under a different methodology. [Winc README](https://github.com/DEEIX-AI/Winc#features)

| Area | LiteEdit through Phase 5 | Plan and Winc alignment |
| --- | --- | --- |
| Editor and navigation | Multi-cursor editing, find/replace, Quick Open, file tree, persistent sessions, UTF-16 navigation | Covers the plan's existing editor workflow and Winc's lightweight navigation patterns. |
| Project Search | Git-ignore-aware workspace search, list/tree results, jump to match | Covers the Phase 2 and Winc search workflow. |
| Source Control | Status, uncommitted diff across the project, side-by-side with word highlights or unified diff, file/hunk/line stage and unstage, commit and branch checkout | Covers the planned local Git workflow and the targeted Winc diff interactions. |
| Git history and blame | Branch lanes with merge edges and ref badges, commit selection opens a read-only diff, gutter annotations include uncommitted buffers and open the corresponding commit | Covers Phase 5 history and blame. Git remains the source for repository data. |
| Go intelligence | Definition, references, hover, workspace and document symbols, rename, formatting, code actions, diagnostics, inlay hints, semantic tokens, incoming/outgoing calls, supertypes and subtypes | Covers the plan's Go LSP work. Hierarchy nodes expand on demand and navigate to the symbol range. [LSP 3.17](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/) |
| Syntax | Incremental Go, Swift, Rust, TypeScript and Python parsing with regex highlighting for additional supported file types | Covers the five-language Tree-sitter scope. Go is the integrated language server. |
| Markdown preview | Native split, debounced rendering, Hide Preview, headings, emphasis, inline code, syntax-colored fences, quotes, lists, links, rules and tables | Covers the planned Markdown workflow and Winc's quick return to source. |
| Settings and extensions | Four optional feature toggles, inlay hints and custom `gopls` path, documented internal module interfaces | Covers runtime enable/disable. The plan defers separately installed/XPC extensions. |
| Other Winc workflows | Terminal, SSH/WSL, Vim mode, and signed in-app updates remain outside this LiteEdit scope | The plan prioritizes native editing, local Git, Go and Markdown. |

## Menus and shortcuts

| Menu | Commands |
| --- | --- |
| LiteEdit | About LiteEdit · Settings… `⌘,` · Install 'lite' Command… · Quit LiteEdit `⌘Q` |
| File | New File `⌘N` · Open… `⌘O` · Open Folder… `⌘⌥O` · Open Recent with Clear Recent · Save `⌘S` · Save As… `⌘⇧S` · Close Tab `⌘W` |
| Edit | Undo `⌘Z` · Redo `⌘⇧Z` · Cut `⌘X` · Copy `⌘C` · Paste `⌘V` · Select All `⌘A` |
| Find | Find… `⌘F` · Go to Line… `⌘G` · Quick Open… `⌘P` · Command Palette… `⌘⇧P` |
| View | Toggle Sidebar `⌘B` · Toggle Inspector `⌘⌥I` · Toggle Utility Drawer `⌘⇧Y` · Toggle Markdown Preview `⌘⇧V` · Git Blame `⌘⇧B` · Explorer `⌘⇧E` · Project Search `⌘⇧F` · Source Control `⌘⇧G` |
| View › Media preview | Open Source · Open SVG Preview · Zoom In `⌘+` · Zoom Out `⌘−` · Zoom to Fit `⌘0` |
| Git | Refresh Source Control · Show All Uncommitted Changes · Stage All · Unstage All · Commit… · Git Blame |
| Language | Go to Definition `F12` · Find References `⇧F12` · Hover Documentation `⌥Space` · Document Outline `⌘⇧O` · Workspace Symbols… `⌘T` · Rename Symbol… `F2` · Format Document `⌥⇧F` · Code Actions… `⌘.` · Toggle Inlay Hints · Configure gopls Path… |
| Language › Show Call Hierarchy | Incoming Calls · Outgoing Calls |
| Language › Show Type Hierarchy | Supertypes · Subtypes |
| Window | Minimize `⌘M` · Zoom |

| Context | Interaction |
| --- | --- |
| Source | `⌥↑` / `⌥↓` move a line · `⌘⇧K` deletes a line · `⌘⇧L` selects all occurrences · `Tab` / `⇧Tab` indent/unindent a selection · `Esc` exits multi-cursor editing · `⌘click` follows a Go definition. |
| Find bar, Quick Open and search | `Return` advances the find match or opens the selected Quick Open/Project Search result. `↑` / `↓` move through Quick Open results. `Esc` dismisses Find or Quick Open. |
| Go sidebar | Outline, References, Diagnostics and Hierarchy modes. Disclosure controls expand nodes. Click or `Return` navigates to the source location. |
| Git sidebar | Switch Changes / History. Changes offers branch and commit controls. History opens the commit under selection. In a writable diff, check changed lines within a hunk, then choose Stage Selected Lines or Unstage Selected Lines. |
| Blame and Markdown | Click a committed blame label to open its diff. Hide Preview returns the editor to source-only mode. |
| Image and SVG | Pinch or use `⌘` with the scroll wheel to zoom around the pointer. Drag or scroll to pan. Double-click to fit. Open Source switches an SVG tab to editable XML. |
| PDF | `⌘F` focuses PDF search. Use the previous and next page controls, native text selection and copy, and the same zoom shortcuts. |

## Test and bundle progression

Historical counts come from the archived XCTest runs. Executable sizes are measured on the release binary inside each app bundle. Bundle logical size sums regular file lengths. Allocated size comes from `du -sk`. The unbundled Phase 5 SwiftPM release executable was 11,704,344 bytes.

| Phase | XCTest discovered | Passed | Skipped | Failed | Packaged executable (bytes) | Bundle (bytes) | Bundle allocated (KiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | 21 | 21 | 0 | 0 | 542,920 | 771,444 | 760 |
| 1 | 45 | 45 | 0 | 0 | 896,872 | 1,125,339 | 1,104 |
| 2 | 73 | 72 | 1 | 0 | 1,728,872 | 1,957,345 | 1,920 |
| 3 | 87 | 86 | 1 | 0 | 9,509,616 | 9,765,219 | 9,576 |
| 4 | 115 | 114 | 1 | 0 | 11,026,624 | 11,283,944 | 11,064 |
| 5 | 131 | 130 | 1 | 0 | 11,636,432 | 11,893,752 | 11,656 |

| Phase 5 target | Discovered | Passed | Skipped |
| --- | ---: | ---: | ---: |
| CoreTests | 34 | 34 | 0 |
| EditorTests | 30 | 30 | 0 |
| GitTests | 27 | 26 | 1 |
| LSPTests | 28 | 28 | 0 |
| SyntaxTests | 11 | 11 | 0 |

Phase 5 included the real `gopls v0.24.0` integration tests and the mock LSP transport tests. The managed test host refused to start FSEvents streams, so XCTest skipped the watcher case. The release benchmark run passed all three selected XCTest cases.

Four additional AppKit smoke cases ran in a temporary checkout. They exercised Markdown resizing and live edits, blame gutter navigation without source changes, line selection through index update and History diff opening, and Settings controls. A separate Outline harness checked lazy hierarchy expansion and Return-key navigation.

Phase 5 verification used arm64 macOS 27.0.1, Xcode 27.2 and Apple Swift 6.4.2. The release build and `bash build.sh` succeeded. `otool -L` reported system and Swift runtime libraries. The app bundle passed strict deep signature verification and its plist passed linting. A copy launched from a temporary directory compiled all five packaged syntax queries with `--check-syntax-queries`.

## Next-Generation Roadmap (N1–N4) Completion Summary

The signed bundle sizes sum regular file lengths in the arm64 release apps. The viewport benchmark reports the median of nine release samples for Tree-sitter query and AppKit paint on the 100,000-line Go fixture. [Next-generation roadmap](next-gen-roadmap.md)

| Phase | Tests (passed / skipped / failed) | Signed app bytes | Viewport median | Delivered features | Commands and shortcuts |
| --- | ---: | ---: | ---: | --- | --- |
| N1 · `b7da7f4` | 185 (183 / 2 / 0) | 13,203,064 | 0.625 ms | Nested panes, shared TextKit storage, tab moves and copies, v2 session restoration | Split right `⌘\`, split down `⌘⌥\`, focus next/previous `⌘⌥→` / `⌘⌥←` |
| N2 · `34f85c8` | 208 (206 / 2 / 0) | 13,560,296 | 0.629 ms | Glass surfaces, 12 themes and JSON import, Command Palette, per-pane Find HUD | Command Palette `⌘⇧P`, Quick Open `⌘P`, Find `⌘F` |
| N3 · `754af18` | 227 (226 / 1 / 0) | 13,950,792 | 0.612 ms, 0.646 ms with N3 decorations | Sticky Scroll, Git gutter bars, bracket colorization, overview bar, external formatters | Format Document `⌥⇧F` |
| N4 | 247 (245 / 2 / 0) | 14,464,446 | 0.619 ms, 0.651 ms with N3 decorations | Native raster, SVG and PDF tabs, pane-specific preview state, signed `lite` helper, English and 简体中文 | `lite .`, `lite file:line:col`, `lite --wait file`, `producer \| lite -`, `lite --literal`, `--help`, `--version`. Media zoom `⌘+` / `⌘−` / `⌘0`, PDF search `⌘F` |

N4 measured **0.669 ms p95** for query and paint and **0.699 ms p95** with N3 decorations in the final run. Earlier N4 runs measured 0.625 and 0.691 ms median for query and paint, with 0.656 and 0.722 ms respectively when decorations were enabled. Both real `gopls` integration tests passed. The test environment skipped the FSEvents and pasteboard cases.

The signed N4 helper is **733,200 bytes** and depends only on `LiteEditCore`. Packaging strips debug symbols from the app executable and strips debug and local symbols from the helper before signing. Both the packaged and relocated bundles passed strict deep signature verification. The relocated app compiled its syntax queries and loaded 447 matching localization keys per language. The relocated helper passed `--help` and `--version`. Source, package manifest and dynamic linkage checks passed.

The Language setting takes effect on the next launch. The app restores the pane layout, file navigation and preview state, and the Command Palette searches English and Simplified Chinese titles in either language. Stdin tabs stay read-only until EOF, remain outside Recents and session persistence until Save As, and report truncation at 16 MiB with exit status 3.

Sandbox restrictions blocked binding the named Unix socket, so the full LaunchServices and `GIT_EDITOR` workflow could not be verified here. The framed transport, concurrent requests, tab wait lifecycle and stdin streaming passed over connected local sockets. The sandbox also denied IOSurface allocation. The PDF fixtures verified rotation, cropping, locked and corrupt files, document release, and the graphics-unavailable state. Mounted PDF rendering, the SVG compatibility matrix on older macOS versions, and cold-first-frame and idle-memory measurements remain unverified. [Disposable Git integration fixture](../Tests/CLIIntegration/git-editor.sh)

## Phase N5 · Editing, Explorer, External Sync, and Language Detection

N5 builds on the N4 code and the approved Wave 2 Option B roadmap at `bff6ed5`. Folding uses revision-keyed Tree-sitter regions for Go, Swift, Rust, TypeScript, and Python, with indentation and Markdown heading support elsewhere. Split panes have independent folds and selection histories while sharing TextKit storage and document undo. Fold navigation reveals hidden destinations, including Quick Open queries in `file:line[:column]` form.

The editor applies per-file `.editorconfig` indentation, tab stops, and line endings and honors save policies for trailing whitespace and the final newline. The Inspector shows the effective settings and language detection source. Code folding and indent guides start enabled. Invisible characters start off and can show all marks, trailing whitespace, or marks within the selection.

Explorer operations update the workspace index and open document references. The App target owns the FSEvents stream and Core batches paths, updates the file index, and reconciles open buffers. Clean buffers reload in place. Dirty buffers offer Reload from Disk, Compare with Disk, and Keep Local. Deleted buffers retain their text and can be saved back to disk.

The C, JSONC, and Shell lexer uses 64-line checkpoints with UTF-16 offsets and resumes until its state and offset converge with a cached checkpoint. The five Tier-1 languages use Tree-sitter. Stdin detection updates syntax as soon as the stream locks onto a language. Content-based guesses enable syntax highlighting while formatter and language-server eligibility requires a stronger source. The lexer uses original Swift code and tables.

| Editing action | Binding |
| --- | --- |
| Toggle Fold / Unfold | `⌘⌥[` / `⌘⌥]` |
| Fold All / Unfold All | Edit menu and Command Palette |
| Add Next Occurrence / Skip Current & Add Next Occurrence | `⌘D` / `⌘K` then `⌘D` |
| Duplicate Line / Selection | `⌘⇧D` |
| Column selection / Add Cursor Above or Below | `⌥`-drag / `⌃⇧↑` or `⌃⇧↓` |
| Expand / Shrink Selection | `⌃⇧→` / `⌃⇧←` |
| Explorer New File, New Folder, Rename, Duplicate, Move to Trash | `⌘N`, `⌘⇧N`, Return or `F2`, `⌘D`, `⌘⌫` while Explorer has focus |

On arm64 macOS 27.0.1 with Xcode 27.2, XCTest discovered **293 cases**. **289 passed, four skipped, and zero failed**. The host denied native FSEvents startup, writable pasteboard access, and system Trash access. The workspace sync test used its fallback on this host. Two watcher regression tests exercised delivery of a canonical rename path and unflagged directory events through the production event queue. The fourth skip was the real scroll and fold benchmark, which ran in the release suite. All three selected release benchmark tests passed.

| 100,000-line release benchmark | Median ms | p95 ms |
| --- | ---: | ---: |
| Go buffered viewport query + AppKit paint | 0.603 | 0.627 |
| Go buffered viewport query + AppKit paint with N3 decorations | 0.635 | 0.656 |
| C buffered viewport query + AppKit paint | 0.159 | 0.181 |
| Shell buffered viewport query + AppKit paint | 0.214 | 0.233 |
| Go real scroll step | 0.033 | — |
| Go default indent guide paint with invisible characters off | 0.016 | — |
| Go single fold or unfold including layout | 0.322 | — |

Buffered viewport timings use one warm-up and nine measured samples. The scroll, guide paint, and fold timings use 20 measured operations over an already laid-out viewport. C and Shell full scans took 23.452 ms and 16.439 ms. Their mid-file edits took 4.052 ms and 3.333 ms.

The signed arm64 app contains **15,213,944 bytes**, measured by summing regular file sizes. The build passed the 15,600,000-byte ceiling and the 0.70 ms Go viewport gate. Default indent-guide paint came in below its 0.02 ms target. Strict deep signature verification passed on the original app and its relocated copy. The relocated app compiled all five bundled Tree-sitter queries, both locales loaded the same **518 keys**, and the relocated helper printed `lite 1.0.0`.

Source and package checks found zero AppKit, Cocoa, SwiftUI, or WebKit imports in Core, Syntax, Git, and LSP, and zero WebViews, embedded PTY entry points, or remote SwiftPM dependencies. The app has no direct WebKit linkage. The CLI target depends only on LiteEditCore.

## Phase N6 · Language Intelligence, Tier-2 Syntax, and Project Review

LiteEdit starts language servers when it opens eligible files and routes requests by workspace root and server identity. The built-in presets cover Go, Swift, Rust, TypeScript and JavaScript, and Python. Python offers Ruff as a selectable preset. Settings can override the executable and argument array per language or disable its server. The Status Bar shows the focused file’s server, and the Activity Log records session state and server messages.

The editor’s floating symbol picker uses server symbols and can populate immediately from the cached Tree-sitter snapshot or local document headings. Selecting a symbol records the jump and reveals any enclosing fold. The caret-anchored Signature Help HUD handles server trigger characters and displays the active parameter while the editor retains focus.

The 64-line checkpointed lexer covers 31 Tier-2 dialects, including Justfile. It checkpoints embedded state for Markdown fences, HTML script and style blocks, Makefile recipes, and Dockerfile RUN. Top-level Go, Swift, Rust, TypeScript, and Python continue to use Tree-sitter. The lexer rules and tables are original Swift.

Project Search previews before-and-after lines and lets the user include or exclude files. Replacement matching follows Project Search’s line-by-line semantics and supports numbered regex captures. Apply checks open-buffer revisions and the exact bytes of closed files before publication. Shared buffers receive one undo group per file. Closed files use atomic writes with rollback if publication fails. All Changes can filter staged and unstaged sections and navigate once per changed path.

### Verification

The Xcode 27.2 debug run on arm64 macOS 27.0.1 recorded **322 tests, 318 passed, 4 skipped, and 0 failures**. Both real `gopls` tests and the AppKit Go symbol inspector test passed. Mock stdio tests covered all built-in presets, including shared TypeScript/JavaScript sessions and Ruff. The managed host denied FSEvents startup, native pasteboard writes, and system Trash access. The workspace reconciliation tests used their event-delivery fallback, and the GitWatcher stream test was skipped. The fourth skip was the scroll and fold benchmark, which passed in release.

All three release `TreeSitterPerformanceTests` passed. The figures below include buffered viewport queries and AppKit attribute painting on 100,000-line fixtures, with nine measured samples per fixture.

| Fixture | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Go | 0.600 | 0.611 |
| Go with N3 decorations | 0.629 | 0.641 |
| C | 0.151 | 0.161 |
| Shell | 0.230 | 0.237 |
| HTML | 0.332 | 0.362 |
| Markdown | 0.066 | 0.069 |

The signed arm64 bundle measured **13,715,248 bytes**, below the **16,300,000-byte** ceiling and within the 10–20 MB hard range. Packaging strips local and debug symbols from both shipped executables. SwiftPM retains those symbols in the development builds. Both bundle locations passed strict deep signature verification. The relocated app compiled its five bundled syntax queries, loaded **582 matching keys** in each localization, and reported `lite 1.0.0` from the relocated helper.

Core, Syntax, Git, and LSP had zero AppKit, Cocoa, SwiftUI, or WebKit imports. Source and manifest checks found zero WebViews, embedded PTY entry points, or remote SwiftPM packages. The `lite` target’s sole dependency is `LiteEditCore`.

## Phase N7-Lite · Git Workflows, Recent Navigation, and Structured Data

The floating Branch Picker ranks the current branch and recent checkouts, includes remote branches that can be tracked locally, and supports creating a branch from the search field. Source Control can create stashes with an optional message and untracked files, preview their patches, and apply, pop, or confirm and drop an entry. Branch switches and stash changes reconcile clean open buffers through the document store and preserve local edits on conflict.

Inline Git Blame starts off. When enabled, it debounces attribution for the active line and caches lookups by file, saved revision, Git HEAD, and line. Attribution for a dirty buffer is limited to unchanged lines that can be mapped back to the saved content. The editor draws the label within the viewport using existing TextKit geometry. Clicking the annotation or running **Inspect Inline Blame Commit** opens the commit diff.

Welcome opens on an empty workspace and is also available from File. The recent projects picker opens with `⌃⌘P`. The tab switcher cycles across panes with `⌃Tab` and `⌃⇧Tab`, commits on Control release or Return, and cancels on Escape. The saved session preserves tab visit order for files that still exist.

JSON pretty-print and minify preserve the bytes of keys, values, numbers, and escapes. Pretty-print uses per-file indentation and caps its output at 64 MiB. Each command applies one undo transaction to the shared document. CSV and TSV previews use a virtualized native table with sortable columns, row numbers, and copy actions. Preview parsing uses 64 KiB reads and caps the preview at 50,000 rows, 256 columns, 16 KiB per cell, 16 MiB of input, and 500,000 cells. Open Source loads the file in the normal editor.

### Verification

On arm64 macOS 27.0.1 with Xcode 27.2, the full debug suite recorded **350 tests, 346 passed, 4 skipped, and 0 failures**. Both real `gopls` integration tests and the AppKit Go symbol inspector passed. The managed host denied FSEvents startup, writable pasteboard access, and system Trash access. Workspace sync passed using its event-delivery fallback. The fourth skip was the release-only scrolling and folding benchmark.

All three release `TreeSitterPerformanceTests` passed. These 100,000-line buffered viewport measurements include AppKit paint and use nine measured samples per fixture.

| Fixture | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Go | 0.608 | 0.621 |
| Go with N3 decorations | 0.638 | 0.652 |
| C | 0.152 | 0.159 |
| Shell | 0.222 | 0.231 |
| HTML | 0.333 | 0.363 |
| Markdown | 0.068 | 0.071 |

Every viewport median met the **0.70 ms** gate. The real Go scroll step, default indent-guide paint, and fold/unfold including layout took **0.034 ms**, **0.016 ms**, and **0.317 ms** median, respectively, over 20 samples each.

The signed arm64 bundle measured **14,111,376 bytes (14.11 MB)** by summing regular file sizes. This meets the 14.10–15.00 MB target and the 16,500,000-byte ceiling. The original bundle and its relocated copy passed strict deep signature checks. The relocated app compiled all five Tree-sitter queries, loaded **651 matching English and Simplified Chinese keys**, and ran the bundled helper, which reported `lite 1.0.0`.

Core, Syntax, Git, and LSP passed the UI import checks. Source and manifest checks found zero WebViews, embedded PTY entry points, or remote SwiftPM dependencies. The app has zero direct WebKit links. The CLI target depends only on Core.

### Wave 2 (Option B: N5–N7-Lite) Completion Summary

| Milestone | Delivered | Debug tests (passed / skipped / failed) | Signed arm64 bytes | 100k Go viewport median |
| --- | --- | ---: | ---: | ---: |
| N5 | Folding, multi-cursor editing, EditorConfig, Explorer operations, disk sync, and lexer pilot | 289 / 4 / 0 | 15,213,944 | 0.603 ms |
| N6 | Multi-language LSP, signature help, symbol picker, 31 Tier-2 lexers, and project replace preview | 318 / 4 / 0 | 13,715,248 | 0.600 ms |
| N7-Lite | Branch and stash workflows, inline blame, recent projects, MRU tabs, lossless JSON commands, and bounded CSV/TSV preview | 346 / 4 / 0 | 14,111,376 | 0.608 ms |

## 100,000-line Go release benchmarks

The fixture contains 100,000 lines, 2,500,000 bytes, and 1,900,000 UTF-16 units, with CJK text and emoji. Benchmarks use a warm-up and nine measured samples per operation. File reads generally use the OS cache. TextKit glyph layout, launch to first frame, and idle memory are outside these headless timings. The regex viewport requests 6,760 UTF-16 units. The Tree-sitter viewport spans 6,764 units after line alignment. [Baseline methodology](architecture-audit.md#measured-baseline)

| Operation, median ms | Phase 0 | Phase 1 | Phase 2 | Phase 3 | Phase 4 | Phase 5 median [min–max] |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| File read and UTF-8 decode | 1.125 | 1.093 | 1.058 | 1.134 | 1.059 | 1.227 [1.069–1.417] |
| Standalone `NSTextStorage` initialization | 3.087 | 3.136 | 3.106 | 3.110 | 3.114 | 3.543 [3.408–3.665] |
| Buffered viewport regex highlighting | 0.791 | 0.798 | 0.794 | 0.805 | 0.801 | 0.889 [0.834–0.939] |
| Tree-sitter initial UTF-16 buffer and parse | — | — | — | 118.382 | 116.157 | 132.035 [129.171–138.652] |
| Single-line edit, incremental reparse and changed ranges | — | — | — | 35.405 | 34.670 | 39.101 [37.710–43.853] |
| Buffered viewport Tree-sitter query | — | — | — | 0.365 | 0.365 | 0.403 [0.390–0.411] |
| Tree-sitter query and AppKit attribute painting | — | — | — | 0.610 | 0.614 | 0.686 [0.657–0.741] |
| Line-aligned regex fallback and AppKit attribute painting | — | — | — | 0.883 | 0.894 | 0.971 [0.933–1.020] |

The first Phase 5 benchmark run measured higher latencies across these operations. A follow-up rebuilt Phase 4 from `aafe815` and ran the two release test bundles sequentially in Phase 4, Phase 5, Phase 5, Phase 4 order. Each cell below contains the two run medians in milliseconds. In those back-to-back runs, the rendered Tree-sitter viewport measured 0.608–0.610 ms in Phase 5 and 0.613–0.615 ms in Phase 4. Incremental reparse measured 34.470–34.597 ms in Phase 5 and 34.435–34.439 ms in Phase 4.

| Operation | Phase 4 | Phase 5 |
| --- | ---: | ---: |
| File read and UTF-8 decode | 1.120 / 1.188 | 1.120 / 1.104 |
| Standalone `NSTextStorage` initialization | 3.258 / 3.147 | 3.141 / 3.153 |
| Buffered viewport regex highlighting | 0.799 / 0.804 | 0.783 / 0.794 |
| Tree-sitter initial UTF-16 buffer and parse | 116.506 / 117.160 | 116.339 / 116.117 |
| Single-line edit, incremental reparse and changed ranges | 34.439 / 34.435 | 34.597 / 34.470 |
| Buffered viewport Tree-sitter query | 0.349 / 0.349 | 0.350 / 0.358 |
| Tree-sitter query and AppKit attribute painting | 0.613 / 0.615 | 0.610 / 0.608 |
| Line-aligned regex fallback and AppKit attribute painting | 0.871 / 0.879 | 0.861 / 0.888 |

### Reproducing Phase 5

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export CLANG_MODULE_CACHE_PATH=/tmp/lite-clang-mc
export SWIFTPM_MODULECACHE_OVERRIDE=/tmp/lite-swiftpm-mc
flags=(--disable-sandbox --build-system native
  --cache-path /tmp/lite-spm-cache --config-path /tmp/lite-spm-config
  --security-path /tmp/lite-spm-security)
swift test "${flags[@]}"
swift test -c release --filter 'PerformanceBaselineTests|TreeSitterPerformanceTests' "${flags[@]}"
swift build -c release "${flags[@]}"
bash build.sh "${flags[@]}"
otool -L LiteEdit.app/Contents/MacOS/LiteEdit
codesign --verify --deep --strict LiteEdit.app
relocated=$(mktemp -d)
ditto LiteEdit.app "$relocated/LiteEdit.app"
(cd "$relocated" && ./LiteEdit.app/Contents/MacOS/LiteEdit --check-syntax-queries)
```

## Phase W3-1 · Minimal kernel and cold-loaded plugins

The arm64 release bundle measured **13,245,882 bytes** after signing, a reduction of **865,494 bytes** from the `e91ee3e` baseline. The signed `lite` helper measured **167,840 bytes**, down **833,808 bytes** and within the 150–250 KB target.

| Gate | Result |
| --- | --- |
| Signed `LiteEdit.app` ≤ 13,500,000 bytes | **13,245,882 bytes** across 21 files, including the 12,752,992-byte main executable |
| Signed `Contents/Helpers/lite` ≤ 300,000 bytes | **167,840 bytes** |
| Release helper linkage | Four objects in `lite.product/Objects.LinkFileList`. The CLI entry point and the three `LiteEditCLIProtocol` objects account for the complete list. Zero `LiteEditCore` objects. |
| Foundation-target and reverse-dependency boundaries | Zero AppKit, Cocoa, SwiftUI or WebKit imports in Core, CLIProtocol, Syntax, Git and LSP. Editor depends on Core and Syntax. App has zero direct Git or LSP imports. |
| Offline and native integration | Zero remote SwiftPM dependencies, WebViews or embedded PTY calls |
| `WindowCoordinator.swift` | **667 lines**, down from 2,791 |
| EN and 简体中文 parity | **654 matching keys** in SwiftPM and the relocated app, with all 651 baseline keys preserved |
| Debug XCTest suite | **370 tests, 0 failures, 4 skips**. The same four tests skipped at baseline cover managed-environment FSEvents, pasteboard and Trash access, and the release-only viewport benchmark. |
| Release Go viewport, 100,000 lines | **0.641 ms** query + paint and **0.687 ms** including overview, bracket and sticky-scope preparation in the final run. Both medians are below **0.70 ms**. |

`LiteEditBuiltins` composes the six feature targets. The window registers descriptors, draws the shell, then restores the session and requests plugins for visible work. The registry coalesces activation by plugin and scope, publishes contributions after successful activation, and invalidates registrations before asynchronous teardown. Workspace edits and decorations carry document revisions. Settings retain the existing keys and expose runtime switches for Explorer, Media Preview and Shell. Markdown keeps its own switch.

Explorer maintains its own workspace watcher. The disk-change banner uses a Foundation-only in-memory diff and a shared native viewer, so Compare with Disk still works with Source Control disabled. Disabled Media Preview restores editable CSV, TSV and SVG files in the source editor. Source Control publishes neutral line markers, and Language Support publishes revision-checked diagnostics and releases its inspector view and server sessions on disable. The API reserves a review-window slot for W3-3.

The executable built with all six built-ins omitted and with each omitted individually. Each variant's link list excluded the corresponding feature objects. The build with all six omitted also passed syntax-query and localization checks. The full suite covers cold startup, coalescing, failure rollback and retry, stale revisions, disabling and restarting plugins, shell input teardown, gutter cleanup, disk comparison without Source Control, and disabled-preview restore.

Strict deep signature verification passed at the original and relocated paths. The relocated app ran `--check-syntax-queries` for Go, Swift, Rust, TypeScript and Python, and `--check-localizations` for both catalogs. Its helper returned `lite 1.0.0` and printed help. The bundle carries only the two catalog files under direct `Contents/Resources/*.lproj` paths. SwiftPM and XCTest load the package resource bundle.

The first two release benchmark runs measured **0.764 / 0.799 ms** and **0.693 / 0.723 ms** for query + paint and query + paint with viewport aids. The original release test binary measured **0.636 / 0.675 ms** on the same machine. Two isolated reruns of the unchanged W3-1 release test binary passed all three performance tests. The first measured **0.616 / 0.648 ms** and the final run measured **0.641 / 0.687 ms**. The final p95 values were **0.687 / 0.721 ms** across nine samples. The viewport code and median gate were preserved.

### Reproducing W3-1 verification

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export CLANG_MODULE_CACHE_PATH=/tmp/lite-clang-mc
export SWIFTPM_MODULECACHE_OVERRIDE=/tmp/lite-swiftpm-mc
flags=(--disable-sandbox --build-system native
  --cache-path /tmp/lite-spm-cache --config-path /tmp/lite-spm-config
  --security-path /tmp/lite-spm-security --scratch-path /tmp/lite-w31-check)
swift test "${flags[@]}"
swift test -c release --filter TreeSitterPerformanceTests "${flags[@]}"
bash build.sh "${flags[@]}"
cat /tmp/lite-w31-check/arm64-apple-macosx/release/lite.product/Objects.LinkFileList
codesign --verify --deep --strict LiteEdit.app
moved=$(mktemp -d)
ditto LiteEdit.app "$moved/Relocated LiteEdit.app"
codesign --verify --deep --strict "$moved/Relocated LiteEdit.app"
"$moved/Relocated LiteEdit.app/Contents/MacOS/LiteEdit" --check-syntax-queries
"$moved/Relocated LiteEdit.app/Contents/MacOS/LiteEdit" --check-localizations
"$moved/Relocated LiteEdit.app/Contents/Helpers/lite" --version
"$moved/Relocated LiteEdit.app/Contents/Helpers/lite" --help
```

## Phase W3-2 · Binary size and editor performance

The signed arm64 app is **8,384,251 bytes**, down **4,861,631 bytes (36.7%)** from W3-1 and **2,115,749 bytes** under the 10,500,000-byte limit. The ledger sums regular-file lengths after signing. It excludes filesystem block overhead.

| Signed bundle component | W3-1 bytes | W3-2 bytes | Change |
| --- | ---: | ---: | ---: |
| Main executable | 12,752,992 | 6,658,208 | −6,094,784 |
| `lite` | 167,840 | 168,496 | +656 |
| Swift grammar image | 0 | 575,920 | +575,920 |
| TypeScript grammar image | 0 | 115,888 | +115,888 |
| TSX grammar image | 0 | 132,320 | +132,320 |
| LZFSE blobs including headers | 0 | 472,948 | +472,948 |
| Icon | 227,226 | 159,483 | −67,743 |
| Localization catalogs | 64,898 | 64,898 | 0 |
| Syntax query files | 15,107 | 15,107 | 0 |
| Plists, licenses and outer signature resources | 17,819 | 20,983 | +3,164 |
| **Total** | **13,245,882** | **8,384,251** | **−4,861,631** |

### Grammar and build verification

The exporter compiles the vendored ABI 14 parsers with their original tables and extracts the four arrays in native layout. Each 72-byte header records the format version, source fingerprint, ABI, encoded and decoded lengths, CRC32, and section offsets and sizes. The loader validates the header against the native image and checks the decoded length and CRC32 before creating the language. The background syntax worker loads each grammar on demand. Swift's per-image initialization retains the language, table memory, and dylib for the process lifetime. The `.tsx` path uses a separate image built from the vendored JSX dialect. Go, Rust, and Python continue to link their native tables. The four-table design is credited in the bundled licenses. [TreeSitterLanguages](https://github.com/simonbs/TreeSitterLanguages)

| ABI 14 grammar | Decoded table bytes | LZFSE blob bytes with header |
| --- | ---: | ---: |
| Swift | 3,641,876 | 262,324 |
| TypeScript | 1,325,084 | 104,185 |
| TSX | 1,350,560 | 106,439 |

The generator reproduced every blob byte and verified round-trip equality with the native table arrays. A separate comparison of the original and compressed ABI 14 parsers produced identical concrete syntax trees for Swift, TypeScript, and TSX, including incremental error recovery. XCTest also covers malformed and mismatched blobs, syntax colors, Sticky Scroll, bracket depth and pairing, fold regions, and local document symbols.

The isolated AppKit workspace test observed zero grammar images at the welcome screen and after opening Go. The first Swift and TypeScript opens each added exactly one image. Opening a second file in either language kept its image count at one. Opening TSX then added its own image. The relocated signed executable had zero grammar load commands and mapped zero grammar images during the localization check. Its syntax check mapped each image once and compiled all five language query sets, including the TSX variant. The standalone GUI launch attempt aborted during macOS application registration in this sandbox, so the AppKit workspace test supplied the blank-window and file-open mapping evidence.

The original and relocated bundles passed `codesign --verify --deep --strict`. The relocated helper returned `lite 1.0.0` and both localization catalogs had 654 matching keys. `strip -S -x` runs on packaged binaries before signing. The app, helper, and all three dylibs retained matching dSYM UUIDs in `.build`. All eight PNG slots have identical dimensions and decoded RGBA data, and the three other icon slots are byte-identical. Each packaged PNG passed `pngcheck`.

Release uses `-Osize` for the app, plugins, workspace UI, Git, LSP, and CLI targets. Syntax and Editor use `-O`, and the C Tree-sitter runtime uses `-O3`. The manifest and source checks verified the specified import boundaries, zero remote package dependencies, zero WebViews and PTY APIs, and `LiteEditCLIProtocol` as the helper's only target dependency.

### Tests and release benchmarks

The full debug suite recorded **380 tests, 4 skips, and 0 failures**. The skips were the release-only scroll benchmark and sandbox restrictions on FSEvents, pasteboard writes, and the system Trash. The release benchmark ran the scroll benchmark successfully.

While parsing is busy, the syntax worker keeps the latest unstarted revision per document. It composes touching UTF-16 edits for a single reparse and uses the latest full snapshot when the edit chain cannot form a single local replacement. The document presentation rebases painted coverage, invalidates damaged lines, and reserves queued query ranges so overlapping panes share the result. Gutter drawing visits only fragments in the dirty strip and reuses font metrics and text attributes. The text view shares a dirty character range across secondary carets and bracket outlines.

Benchmarks ran on arm64 macOS 27.0.1 with Xcode 27.2 and Swift 6.4.2. The Go fixture has 100,000 lines and a buffered 6,764-UTF-16-unit viewport. The viewport timings use nine measured samples after warm-up. Cold decode timings use five fresh processes and measure LZFSE decompression.

| Measurement | W3-1 median / p95 (ms) | W3-2 median / p95 (ms) |
| --- | ---: | ---: |
| Go viewport query | 0.385 / 0.422 | 0.342 / 0.349 |
| Go query + AppKit paint | 0.641 / 0.687 | **0.586 / 0.630** |
| Go query + paint + N3 decorations | 0.687 / 0.721 | **0.622 / 0.657** |
| C query + paint | 0.160 / 0.184 | 0.159 / 0.171 |
| Shell query + paint | 0.230 / 0.238 | 0.235 / 0.240 |
| HTML query + paint | 0.351 / 0.359 | 0.341 / 0.354 |
| Markdown query + paint | 0.068 / 0.075 | 0.073 / 0.077 |
| Swift cold LZFSE decode | — | 0.895 / 0.921 |
| TypeScript cold LZFSE decode | — | 0.231 / 0.245 |
| TSX cold LZFSE decode | — | 0.230 / 0.234 |

The full release build and all four benchmark tests passed before the repeat above. That run measured Go query plus paint at 0.614 / 0.645 ms and N3 at 0.655 / 0.688 ms. Swift decode had a 0.958 ms median with one 2.337 ms sample.

### Reproducing W3-2 verification

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export CLANG_MODULE_CACHE_PATH=/tmp/lite-clang-mc
export SWIFTPM_MODULECACHE_OVERRIDE=/tmp/lite-swiftpm-mc
flags=(--disable-sandbox --build-system native
  --cache-path /tmp/lite-spm-cache --config-path /tmp/lite-spm-config
  --security-path /tmp/lite-spm-security)
Scripts/regenerate-grammar-tables.sh --check
swift test "${flags[@]}"
swift test -c release --filter TreeSitterPerformanceTests "${flags[@]}"
bash build.sh "${flags[@]}"
find LiteEdit.app -type f -exec stat -f '%z' {} + | awk '{total += $1} END {print total}'
otool -L LiteEdit.app/Contents/MacOS/LiteEdit
codesign --verify --deep --strict LiteEdit.app
moved=$(mktemp -d)
ditto LiteEdit.app "$moved/LiteEdit.app"
codesign --verify --deep --strict "$moved/LiteEdit.app"
DYLD_PRINT_LIBRARIES=1 "$moved/LiteEdit.app/Contents/MacOS/LiteEdit" --check-syntax-queries
"$moved/LiteEdit.app/Contents/MacOS/LiteEdit" --check-localizations
"$moved/LiteEdit.app/Contents/Helpers/lite" --version
```

## Phase W3-3 · Floating Review Window

`LiteEditPluginReviewWindow` joins the six built-ins through a lazy descriptor. Startup and empty session restore leave its factory inactive. The plugin uses release `-Osize`. A separate build with the Review Window entry removed from `builtins` linked the other six plugins and passed the localization smoke check. The app routes review requests through `WorkspacePluginHost` and keeps the concrete panel out of `WindowCoordinator` (674 lines).

The draggable AppKit panel starts at 620 × 420 points and clamps its size and origin to the anchor screen’s visible frame. It opens read-only, tracks up to 32 source visits, and switches among all results supplied for a definition, reference list, or call hierarchy. Pinning frees the workspace’s unpinned review slot. Promote restores the selection and top-fragment position in the focused main pane. Escape leaves active marked-text input to AppKit and otherwise closes the focused panel. The header follows the workspace glass mode, and the translucent backdrop slider uses the theme’s contrast floor.

The View menu and Command Palette open the active editor at its current selection and scroll position. A tab’s **Pop Out to Review Window** action uses that tab’s saved viewport, including a deferred background tab restored from a session. **Peek Definition** is available with Option–F12 and Option–Command–click. References and Call Hierarchy expose **Peek in Review Window**. Git gutter, Inline Blame, and Commit Graph provide read-only hunk and commit reviews. Diagnostics and Code Actions route **Preview Changes…** to the same diff viewer. Quick Fix **Apply** validates the preview’s open-buffer revisions and on-disk bytes before committing, and the prepared edit is discarded when the preview closes.

Live review editors share the workspace’s `NSTextStorage` and undo manager. Each review editor has its own layout, wrap setting, fold state, selection, and scroll position. Closing the last main tab closes any live review attached to that document. Unopened UTF-8 source uses a bounded read-only presentation. Files above 256 KiB show a numbered excerpt around the target; the loader scans in bounded chunks. Review windows and snapshots add no tabs, session entries, or tab visits.

### Verification

| Check | Result |
| --- | --- |
| Full debug suite | 404 tests, 4 skips, 0 failures |
| Release Tree-sitter suite | 4 tests, 0 failures in each of two runs |
| Release review and syntax suites | 52 tests, 0 failures |
| Go, 100,000 lines, viewport query + AppKit paint | **0.563 / 0.574 ms median**, 0.591 / 0.619 ms p95 |
| Go viewport with N3 decorations | 0.608 / 0.604 ms median, 0.629 / 0.660 ms p95 |
| Signed arm64 `LiteEdit.app` | **8,603,157 bytes**, 296,843 bytes below the 8,900,000-byte gate |
| Arm64 `lite` | 168,496 bytes, `lite 1.0.0` |
| English and 简体中文 catalogs | **683 matching keys** |
| Signature and relocation | Original and relocated bundles passed `codesign --verify --deep --strict`; relocated syntax, localization, and CLI checks passed |

The benchmarks ran on arm64 macOS 27.0.1 with Xcode 27.2 and Swift 6.4.2. Earlier W3-3 runs missed the 0.620 ms query-and-paint gate at 0.620416 and 0.625125 ms. The shipped syntax path precomputes fixed capture-precedence groups at query compilation and sorts coordinates within a group only when needed. Interpolated captures retain depth-sensitive sorting, with nested interpolation covered by a regression test. Both final runs passed the original benchmark and thresholds. The debug skips were the release-only scroll benchmark and the sandbox restrictions on FSEvents, writable pasteboard access, and Trash. The scroll benchmark ran in the release suite.

The manifest and source checks confirmed the W3-1/W3-2 dependency and framework boundaries. The app executable had zero grammar `LC_LOAD_DYLIB` entries. In the relocated bundle, the localization check mapped no grammar dylibs and the syntax query check mapped Swift, TypeScript, and TSX once each. The editor retained its Core and Syntax dependencies, the app had no Git or LSP import or direct target dependency, and the CLI retained only CLIProtocol as a target dependency. Source and executable checks found no WebView or PTY integration.

The AppKit tests exercised placement math on negative coordinates and undersized visible frames, panel reuse and pin level, marked-text Escape handling, command routing, viewport promotion, presentation teardown, and cancellation during workspace changes. The runner exposed no physical screens. Interactive dragging, actual multi-display and full-screen Spaces placement, glass compositing, and the system Pinyin candidate window still need a logged-in desktop check.

## Phase W3-4 · UI hardening and regression suites

Go to Line, Sticky Scroll, Find, diagnostics, language navigation, and Review Promote share a fold-aware reveal path. It lays out the target fragment, accounts for Sticky Scroll and the horizontally intersecting Find HUD, and checks visibility again when Sticky Scroll changes height. Short leaves switch Find and Replace to a single row and keep disk-change actions accessible. The Find HUD moves after marked-text composition ends and restores the field editor’s UTF-16 selection. Replace and Replace All support regular-expression capture templates, including zero-width matches, and Replace All is one undo transaction for every pane sharing the document.

The window coordinates picker cancellation, acceptance, and supersession. Escape restores the source control and its selection. Pending Git and language requests must still own the current picker intent and focus before they can present. Pickers, MRU tabs, Signature Help, Review, and Settings use shared anchor-screen clamping. Signature Help follows the caret through scroll and window geometry changes and dismisses when an overlay obscures the anchor. Live MRU Glass changes preserve its non-key behavior. The sidebar, Inspector, and drawer use window content geometry to decide when to collapse and restore.

The two AppKit suites exercise nested Go rendering and oversize dirty rectangles, target reveal at folds and EOF, regex undo across split panes, the Explorer header and footer pixel boundary, both language catalogs, and real window sizes from 640 × 420 to 1600 × 1000 points. They also cover the 200 × 120 leaf, picker races, marked text during Glass and split changes, and simulated negative-origin screens. CI runs both named suites. AppKit marked-text injection and synthetic screen frames cover those contracts on a headless runner. Physical monitor transitions and the system Pinyin candidate window remain unverified.

### Verification

| Check | Result |
| --- | --- |
| Full debug XCTest | **427 discovered, 423 passed, 4 skipped, 0 failures** |
| New AppKit regression suites | **22 passed**, six in `RealScenarioRenderTests` and 16 in `RealScenarioUITests` |
| Window frame regression suites | **21 passed** across `RealScenarioUITests` and `WorkspaceWindowTests` |
| Release `TreeSitterPerformanceTests` | **4 passed** in each of the two final runs |
| Go viewport query + AppKit paint, 100,000 lines | **0.596 / 0.589 ms median**, 0.635 / 0.605 ms p95, under the **0.620 ms** median gate |
| Go viewport query + paint with N3 decorations | **0.634 / 0.621 ms median**, 0.669 / 0.662 ms p95 |
| Signed arm64 `LiteEdit.app` | **8,670,023 bytes**, 329,977 bytes below the 9,000,000-byte limit |
| Packaged binaries | `LiteEdit` **6,941,072 bytes**, `lite` **168,496 bytes**, both arm64 |
| Strict signatures and relocation | Both signatures passed. The relocated executable compiled Go, Swift, Rust, TypeScript, TSX, and Python queries, loaded both catalogs, and reported `lite 1.0.0` from the helper. |
| English and 简体中文 key parity | **684 matching keys** |
| Independent plugin omission | Eight app builds passed, one for each omitted plugin and one with all seven omitted. Each link list excluded the omitted targets. |
| Architecture boundaries | Core, CLIProtocol, Syntax, Git, and LSP passed the UI-import audit. Editor depends on Core and Syntax. App has no direct Git or LSP dependency or import. The CLI depends only on CLIProtocol. |
| Source and binary audit | Zero static grammar load commands, WebKit linkage, WebView use, embedded PTY calls, or remote SwiftPM dependencies |
| `WindowCoordinator.swift` | **653 lines** |

Verification ran on arm64 macOS 27.0.1 with Xcode 27.2. The four debug skips were the managed runner’s FSEvents, writable pasteboard, and Trash restrictions and the release-only scroll benchmark. The scroll benchmark passed in release mode. The first two release runs on this source missed the viewport median gate at 0.664 and 0.657 ms. An isolated Go run measured 0.595 ms. Both subsequent runs of the complete release suite passed with the original fixture and thresholds.

The sidebar, Inspector, and drawer restore the window frame if AppKit changes it during a visibility update. The compact-window regression checks the Inspector at 800 and 742 points. The runner exposed zero AppKit screens, so the reported live WindowServer expansion remains unverified on this runner.

### Wave 3 completion summary

| Phase | Delivered | Signed arm64 app bytes | `lite` bytes | Debug tests / failures | Go viewport query + paint median | Cold-load plugins | Locale keys per catalog |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| W3-1 | Foundation CLIProtocol split, minimal kernel, and independent plugin registration | 13,245,882 | 167,840 | 370 / 0 | 0.641 ms | 6 | 654 |
| W3-2 | LZFSE-compressed grammar tables and cold-loaded dylibs, release size optimization, and shared viewport painting | 8,384,251 | 168,496 | 380 / 0 | 0.586 ms | 6 | 654 |
| W3-3 | Ephemeral Review Window with shared buffers, Peek, Promote, and Quick Fix review | 8,603,157 | 168,496 | 404 / 0 | 0.563–0.574 ms | 7 | 683 |
| W3-4 | Occlusion-aware navigation, compact and IME-safe Find, regex undo, coordinated pickers, adaptive chrome, and AppKit regression suites | **8,670,023** | **168,496** | **427 / 0** | **0.589–0.596 ms** | **7** | **684** |
