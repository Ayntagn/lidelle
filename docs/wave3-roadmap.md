# LiteEdit Wave 3 Roadmap · Minimal Kernel, Compression, Ephemeral Review Window & UI Hardening

**Baseline**: Commit `e91ee3e` — **14,111,376 bytes (14.11 MB)** signed arm64 `LiteEdit.app` (`LiteEdit` 12.72 MB, `lite` 1.00 MB), **353 tests**, 100k-line Go viewport **0.609 ms** (0.641 ms with N3 decorations).  
**Primary Sources**: Live web-search audits (`w3-report-arch-size.md` & `w3-report-peek-ui.md`) covering Apple ld64/Swift `-Osize`, macOS `Compression` (LZFSE), MIT `simonbs/TreeSitterLanguages`, CodeEditKit, Point-Free `swift-snapshot-testing`, VS Code/Xcode/Zed/Arc floating review UX, and 70-file LiteEdit UI static audit.

---

## Phase W3-1 · Minimal Kernel, Cold-Load Plugin Architecture & `LiteEditCLIProtocol` Split
**Target signed bundle**: **≤ 13.50 MB** (immediate ~0.85–0.95 MB win from `lite` decoupling + resource dedup!)
1. **Cut `lite` Helper Off `LiteEditCore`**:
   - Extract `LiteEditCLIProtocol` (pure Foundation target with CLI parsing, rendezvous, framing, and socket client).
   - `LiteEditCLI` depends **ONLY on `LiteEditCLIProtocol`** (dropping `lite` from ~1.00 MB to ~150–250 KB!).
   - Deduplicate `Localizable.strings` in `build.sh` (ship single `.lproj` copy in `Contents/Resources/` for release while preserving `Bundle.module` for `swift test` -> saves ~65 KB).
2. **Minimal Kernel & Pluggable Cold-Load Feature Targets**:
   - Decouple reverse dependencies (`LiteEditEditor` consumes neutral gutter/line-marker/symbol/diagnostic DTOs rather than importing `LiteEditGit` directly; neutral disk comparison adapter so Explorer conflict compare works even if SourceControl plugin is disabled!).
   - Define clean `LiteEditPluginAPI` (`EditorPlugin`, `PluginHost`, `PluginDescriptor`, `PluginSlot`, `WorkspaceAction`, `PluginEventFilter`) and `LiteEditBuiltins` composition layer.
   - Split features into independent, cold-loaded SwiftPM plugin targets activated strictly on demand (descriptor-only registration at startup, zero eager watchers/processes/controllers):
     - `LiteEditPluginExplorer`
     - `LiteEditPluginSourceControl`
     - `LiteEditPluginLanguageSupport`
     - `LiteEditPluginMediaPreview`
     - `LiteEditPluginProjectSearch`
     - `LiteEditPluginShell`
     - (Plus clean slot/host registration ready for W3-3 `LiteEditPluginReviewWindow`!)
   - Slim `WindowCoordinator.swift` dramatically (from 2,791 lines down toward a clean kernel shell coordinating panes/focus/sessions/plugins with zero direct feature concrete coupling).
   - Defer post-first-frame session background work (Git/LSP/non-visible sidebar activation).

## Phase W3-2 · Aggressive Binary Size Compression & Performance Optimization
**Target signed bundle**: **≤ 10.50 MB** (stretch **< 10.00 MB**, down from 14.11 MB!)  
**Performance target**: 100k-line Go viewport **≤ 0.60 ms** median (p95 ≤ 0.67 ms), faster cold startup & lower idle memory.
1. **LZFSE-Compressed Tree-sitter Parse Tables + Cold-Loaded Dynamic Grammar Image**:
   - Adapt the MIT `simonbs/TreeSitterLanguages` 4-table extraction approach using macOS's built-in `Compression` framework (`COMPRESSION_LZFSE`) for `CTreeSitterSwift` (3.64 MB → ~262 KB, ~0.45 ms decode!) and `CTreeSitterTypeScript` (1.33 MB → ~104 KB!), keeping Go native-mapped and verifying bit-exact CST, captures, folds, Sticky Scroll, brackets, and incremental edits against a grammar corpus!
   - Build Swift (and optionally TypeScript) parser/scanner as a signed cold-loaded dynamic library in `Contents/Frameworks/` loaded via `dlopen(..., RTLD_NOW | RTLD_LOCAL)` only when a matching file is opened (zero `LC_LOAD_DYLIB` on `LiteEdit`, zero cold-launch grammar RAM!).
   - Preserve MIT attribution where adapted in `Contents/Resources/Licenses/`.
2. **Compiler, Linker & Asset Optimization**:
   - Apply `-Osize` selectively to cold UI/plugin targets (keeping `LiteEditSyntax` and `LiteEditEditor` at `-O`).
   - Tighten main executable symbol exports & `-dead_strip`; losslessly recompress `AppIcon.icns` PNG payloads (~47 KB saved).
3. **Hot-Path Performance Optimization**:
   - Coalesce superseded revisions in `SyntaxWorker` before reparsing.
   - Preserve undamaged `EditorPresentationRegistry` painted coverage across edits instead of clearing all painted ranges, and deduplicate viewport queries across split panes viewing the same document.
   - Restrict `LineNumberView` drawing strictly to `dirtyRect ∩ visibleRect` and cache line-number metrics/attributes.

## Phase W3-3 · Draggable Ephemeral Code Review Window (`LiteEditPluginReviewWindow`)
**Target signed bundle**: stays **≤ 10.70 MB** (+30–60 KB total!).
1. **Native Floating `NSPanel` Review Window (`ReviewPanelController`)**:
   - `.titled + .closable + .resizable + .fullSizeContentView`, `620×420 pt` initial (`360×240 pt` min), clamped to anchor screen `visibleFrame`.
   - Compact header bar with file icon, `filename:line`, symbol breadcrumb, Back/Forward (32-entry history), Read-Only/Quick-Edit lock toggle, Pin Always-on-Top (`⇧⌘T`), Promote ("Open in Main Pane"), overflow `…` (backdrop opacity slider), and Close.
   - Default ephemeral & read-only, excluded from Session/MRU/autosave, `Esc` closes cleanly (respecting IME), reuses single unpinned window for nested jumps.
   - Shares live `EditorPresentationRegistry` storage (0 KiB duplicated text) for open documents; bounded read-only snapshot (256 KiB cap with line-numbered excerpt fallback) for unopened files.
2. **All Entry Points & Companion UX**:
   - Direct command / View menu (`⌃⌘R`: Open in Floating Review Window) & Tab context menu ("Pop Out to Review Window").
   - **Peek Definition (`⌥F12` & `⌥⌘Click`)**, **Call Hierarchy** & **References** (`Peek in Review Window` with multi-result `2 / 8` prev/next switcher!).
   - **Git Gutter / Inline Blame** (`Review Commit` / `Review Hunk`) & **Diagnostics / Quick Fix** (`Preview Changes…` with re-validated Apply).
   - Optional tab tear-off drop outside main window to spawn a review copy.

## Phase W3-4 · Full UI/UX Defect Sweep & Real-Scenario Visual/Interaction Test Suite
1. **Fix All 7 P1 + High-Impact P2 UI Bugs Found in Audit B**:
   - Unified `revealRange` so jumped lines (Go to Line, Definition, References, Diagnostics, Find Next/Prev, Sticky scope click, Promote) are NEVER obscured behind `StickyScrollOverlayView` or `FindBarView` HUD!
   - Compact adaptive `FindBarView` for narrow/short split leaves (`200×120 pt`) without overlapping `DiskChangeBanner`.
   - True regex Replace / Replace All when `.*` is active in `FindBarView` (capturing groups, invalid-regex guard, zero-width safety, single grouped Undo!).
   - Unified picker focus-restore & async dismissal coordinator (`.cancel` / `.accepted` / `.superseded`, preventing late async Git Branch results from closing Command Palette or stealing focus from Explorer filter/Find!).
   - Unified narrow-window split collapse focus handling + IME-safe Glass/Find reparenting + anchor-screen `visibleFrame` clamping for all floating panels + live Signature Help repositioning on scroll/resize + MRU live Glass mode update + `L10n.text` for Call/Type Hierarchy loading text + scroll/clip hardening on Drawer/Diff/Markdown/TabBar/StatusBar/Settings.
2. **Real-Scenario UI Regression Suite**:
   - `Tests/EditorTests/RealScenarioRenderTests.swift`: `NSView.cacheDisplay` pixel assertions + oversized-dirty-rect sentinels + target-line visibility below Sticky Scroll & Find HUD across single/split panes, folding, Light/Dark/3 Glass modes.
   - `Tests/AppTests/RealScenarioUITests.swift`: real `NSWindow` layout sweeps (`640×420` → `1600×1000`, EN & 简体中文), `!hasAmbiguousLayout`, sidebar header bleed pixel sentinel, narrow-pane control hit-testing, floating panel screen clamping & focus contract, and Review Window lifecycle tests.
