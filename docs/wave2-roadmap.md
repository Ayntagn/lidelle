# LiteEdit Wave 2 Roadmap · Option B (Pure Lightweight Native Code Editor)

**Status**: Approved by user (2026-11-30).  
**Product Focus**: Fast, native macOS code viewing, code editing, Git inspection/staging, and symbol/file navigation. **No embedded terminal/PTY** (user uses external terminal `tern`).  
**Baseline**: Commit `7fcdcc9` (N4 complete) — **14,464,446 bytes (14.46 MB)** signed arm64 `LiteEdit.app`, **247 tests** (246 passed, 1 skipped, 0 failures), **0.617 ms** 100k-line Go viewport query+paint (**0.650 ms** with N3 decorations).  
**Hard Constraints**:
- Signed `LiteEdit.app` strictly within **10 MB – 20 MB** (Wave 2 target: **15.5–16.5 MB**, ceiling **17.0 MB**).
- `LiteEditCore`, `LiteEditSyntax`, `LiteEditGit`, `LiteEditLSP` remain **Foundation-only** (zero `AppKit` / `Cocoa` / `SwiftUI` / `WebKit`).
- **Zero WebViews**, **zero remote SwiftPM dependencies**, **zero embedded PTY/terminal**.
- Preserve **≤ 0.70 ms** median 100k-line Go viewport query+paint.
- Clean-room Swift implementation for Winc-inspired workflows (Winc 0.2+ is GPL-3.0). Any adapted `ekesti/limn` (MIT) tables/logic must retain MIT attribution in `Contents/Resources/Licenses/limn.txt`.

---

## Phase N5 · Core Editing Craftsmanship, File Ops & `limn` Minimal Pilot
**Projected signed bundle**: **14.9–15.4 MB** (ceiling **15.6 MB**)

1. **Code Folding** (`LiteEditSyntax` + `LiteEditEditor`):
   - Revision-keyed fold ranges from Tree-sitter snapshots (Go, Swift, Rust, TypeScript, Python) + indent-based fold fallback for other languages.
   - Gutter fold chevrons + commands (`Fold`, `Unfold`, `Fold All`, `Unfold All`, `Toggle Fold`).
   - Per-pane fold state compatible with shared TextKit 1 storage, soft wrap, line numbers, Overview bar, and undo/IME.
2. **Multi-Cursor, Column Selection & Smart Expand/Shrink** (`LiteEditEditor` + `LiteEditSyntax`):
   - `⌘D` add next occurrence, skip next occurrence, duplicate line (`⌘⇧D`), rectangular/column selection, reversible AST-aware expand/shrink selection (word/quote/bracket fallback), word-occurrence highlighting.
   - Single grouped undo transaction across panes, IME/emoji/CRLF safe.
3. **Indent Guides, Invisible Characters & `.editorconfig`** (`LiteEditCore` + `LiteEditEditor` + `LiteEditApp`):
   - Active/passive viewport-only indent guides; invisible character rendering modes (`off`, `selection`, `trailing`, `all`).
   - Upward `.editorconfig` resolver with per-file caching (`indent_style`, `indent_size`, `tab_width`, `end_of_line`, `trim_trailing_whitespace`, `insert_final_newline`), shown in Inspector and honored on save & format.
4. **Explorer File Operations & External Change Coordination** (`LiteEditCore` + `LiteEditApp`):
   - New File, New Folder, Rename, Duplicate, Move to Trash in Explorer sidebar (localized EN + 简体中文).
   - Workspace FSEvents watcher with debounced tree refresh, automatic reload for clean unmodified documents, and non-destructive conflict banner + Compare Diff option when a dirty document changes on disk.
5. **`limn`-Inspired Deterministic Language Detection & Resumable Lexer Pilot** (`LiteEditCore` + `LiteEditSyntax`):
   - Priority chain: manual override → exact filename (`Makefile`, `Dockerfile`, `Brewfile`, `CMakeLists.txt`, etc.) / extension → limited modeline → parsed shebang (`env -S`, BOM/CRLF safe) → high-confidence content heuristics (enabling automatic highlighting for `cmd | lite -` stdin buffers and extensionless files, while guarding LSP/formatters against weak guesses).
   - Resumable UTF-16-safe state-machine lexer engine with **64-line state checkpoints** and differential tests against full scan, piloted on **C, JSONC, and Shell/Bash** (verifying multi-line comments, strings, escapes, and heredocs).

---

## Phase N6 · Multi-Language LSP, `limn` ~30-Language Lexer & Project Replace Preview
**Projected signed bundle**: **15.3–16.0 MB** (ceiling **16.3 MB**)

1. **Multi-Language External LSP + Signature Help & Floating Document Symbol Picker** (`LiteEditLSP` + `LiteEditSyntax` + `LiteEditApp`):
   - Generalize `LanguageServerManager` to `(workspaceRoot, serverID)` sessions with auto-discovery presets for `gopls` (Go), `sourcekit-lsp` (Swift), `rust-analyzer` (Rust), `typescript-language-server` (TS/JS), `pyright-langserver` / `ruff` (Python) + user-configured local server entries in Settings.
   - Add **Signature Help**, fast floating **Go to Symbol in Editor (`⌘⇧O`)** with local Tree-sitter fallback when no LSP is active, and verify `⌘.` Quick Fix / `⌘T` Workspace Symbols / Goto Def / References / Rename across configured languages.
2. **`limn` Lean Port (~30 Tier-2 Languages + Embedded Injection)** (`LiteEditSyntax`):
   - Expand N5's verified resumable checkpointed lexer to ~30 Tier-2 languages (C, C++, Objective-C, Java, Kotlin, C#, Zig, Bash, Dockerfile, Makefile, Diff, JSON/JSONC, YAML, TOML, SQL, Protobuf, GraphQL, INI, CMake, HCL, Nginx, HTML, CSS, SCSS, Markdown, XML, JS/JSX, Ruby, Lua) plus Markdown fenced-code, HTML `<script>`/`<style>`, and Makefile/Dockerfile Shell injection.
   - Keep all 5 Tier-1 languages on Tree-sitter; preserve MIT license file if adapting `limn` tables.
3. **Project-Wide Replace Preview & Changed-File Review Flow** (`LiteEditCore` + `LiteEditApp`):
   - Extend `⌘⇧F` Project Search with cancellable Replace Preview (match/file previews + revision/disk-snapshot safety check before writing).
   - Add quick review navigation across changed Git files (next/previous changed file, staged/unstaged filter in All Changes).

---

## Phase N7-Lite · Git Quick Workflows, Inline Blame & Recent Projects / MRU Tabs
**Projected signed bundle**: **15.6–16.5 MB** (ceiling **17.0 MB**)

1. **Git Quick Workflows** (`LiteEditGit` + `LiteEditApp` + `LiteEditEditor`):
   - Searchable **Branch Picker** (recent branches, checkout, create branch).
   - **Git Stash Manager** (create, list, diff preview, apply, pop, drop).
   - Optional **Inline Blame Lens** at end of current line (subtle muted author/time/commit hint, toggleable in Settings & Command Palette, click to view commit/blame).
2. **Recent Projects Launcher & MRU Tab Switcher** (`LiteEditCore` + `LiteEditApp`):
   - Native macOS empty-state Welcome / Recent Projects view, searchable Recent Projects picker, and `⌃Tab` / `⌃⇧Tab` MRU tab switcher.
3. **Structured Data Quick Inspection** (`LiteEditCore` + `LiteEditApp`):
   - Lossless JSON Pretty-Print / Minify commands (preserving key order & number literals) + bounded read-only CSV/TSV virtualized `NSTableView` preview.
