# Lidelle

Lidelle is a native macOS editor for opening, browsing, and quickly editing code, built with Swift and AppKit.

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-blue)](https://arietan.github.io/lite-edit/)
[![Swift 5.9](https://img.shields.io/badge/Swift-5.9-orange)](https://arietan.github.io/lite-edit/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green)](LICENSE)
[![Download DMG](https://img.shields.io/github/v/release/arietan/lite-edit?label=Download&color=blue)](https://github.com/arietan/lite-edit/releases/latest)

**[Website](https://arietan.github.io/lite-edit/)** · **[Download](https://github.com/arietan/lite-edit/releases/latest)** · **[Source](https://github.com/arietan/lite-edit)**

---

## Screenshots

![Lidelle — Main Editor](screenshots/main-editor.png)

*Syntax highlighting, sidebar file tree, tabbed editing, line numbers, and status bar.*

<details>
<summary>Quick Open (Cmd+P)</summary>

![Quick Open](screenshots/quick-open.png)

</details>

<details>
<summary>Find & Replace (Cmd+F)</summary>

![Find & Replace](screenshots/find-replace.png)

</details>

---

## Who This Is For

Lidelle is for macOS developers who want a **fast, zero-overhead editor** alongside their main IDE. Use it when you want to:

- **Open a repo instantly** — browse code and read through files without waiting for VS Code to load
- **Make quick edits** — fix a typo, tweak a config, update a script, and close
- **Review files** — read through Markdown, JSON, YAML, or logs with syntax highlighting and zero lag
- **Stay in flow** — keep a snappy editor open for side tasks while your IDE handles the heavy project

### Who This Is Not For

Lidelle is not trying to replace VS Code, Xcode, or Sublime Text. If you need extensions, LSP, integrated terminals, or Git UI, use those. Lidelle is the tool you reach for when you want to **open, read, edit, and move on — in seconds**.

---

## Why Lidelle?

The signed arm64 Lidelle app bundles its syntax grammars, two language catalogs, and the `lite` command-line helper in about 9.3 MB.

### Size Comparison

| Editor | App Size | RAM at Idle | Runtime |
|---|---|---|---|
| **Lidelle** | **~9.3 MB** | **~20 MB** | Native (AppKit) |
| Sublime Text | ~40 MB | ~90–140 MB | Native (C++) |
| VS Code | ~400 MB | ~226+ MB | Electron (Chromium + Node.js) |

The entire app — editor, syntax highlighter, file explorer, session persistence — compiles to a single sub-megabyte binary from ~3,000 lines of Swift. Zero dependencies. Zero frameworks. Just `swift build`.

### What Makes It Different

- **Instant launch** — no runtime to bootstrap, opens in milliseconds
- **Native macOS citizen** — built on AppKit and TextKit, uses system text rendering, respects macOS conventions
- **Single binary** — no `node_modules`, no embedded Chromium, no support files
- **Session persistence** — remembers your folder, open tabs, cursor positions, and window state across restarts
- **Multi-cursor editing** — VS Code-style Cmd+Shift+L to rename across a file in one shot

---

## Features

- **Syntax highlighting** for 20+ languages (Swift, Python, JS/TS, Rust, Go, C/C++, Java, HTML, CSS, JSON, YAML, SQL, and more)
- **Tabbed editing** with Cmd+W to close, Cmd+click for new tab
- **Sidebar file explorer** with folder tree navigation
- **Find & Replace** with regex support and match count
- **Quick Open** (Cmd+P) for fast file switching
- **Session persistence** — reopens your folder, files, cursor positions, and window state on relaunch
- **Line numbers** with current-line highlighting
- **Status bar** showing cursor position and detected language

### Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| Cmd+N | New file |
| Cmd+O | Open file |
| Cmd+Option+O | Open folder |
| Cmd+S | Save |
| Cmd+Shift+S | Save as |
| Cmd+W | Close tab |
| Cmd+F | Find & Replace |
| Cmd+G | Go to line |
| Cmd+P | Quick Open |
| Cmd+B | Toggle sidebar |
| Option+Up/Down | Move line up/down |
| Cmd+Shift+K | Delete current line |
| Cmd+Shift+L | Select all occurrences (multi-cursor edit) |
| Cmd+Shift+O | Go document outline |
| Cmd+T | Go workspace symbols |
| Ctrl+Cmd+J or Cmd+click | Go to definition |
| Option+Cmd+J or Option+Cmd+click | Peek definition |
| Ctrl+Shift+J | Find references |
| Option+Space | Hover documentation |
| Ctrl+Cmd+E | Rename symbol |
| Ctrl+Space or Option+Esc | Show completions |
| Cmd++ / Cmd+=, Cmd+−, Cmd+0 | Zoom in, zoom out, actual size (fit in image and PDF previews) |
| Option+Shift+F | Format Go document |
| Cmd+. | Go code actions |

---

## Install

Download the latest DMG from the [Releases page](https://github.com/arietan/lite-edit/releases/latest), open it, and drag Lidelle to Applications.

> **macOS Gatekeeper note:** Because the app is not signed with an Apple Developer certificate, macOS may show *"Lidelle is damaged and can't be opened."* This is a false positive — run the command below to clear the quarantine flag, or install via Homebrew which handles it automatically:
>
> ```bash
> xattr -rd com.apple.quarantine /Applications/Lidelle.app
> ```

**Or install with Homebrew** (no quarantine issue):

```bash
brew install arietan/lite-edit/lite-edit
```

## Build from Source

Requires **Xcode Command Line Tools** and **macOS 13+**.

```bash
# Build and package the .app bundle
bash build.sh

# Run directly
open Lidelle.app

# Or install to /Applications
cp -r Lidelle.app /Applications/

# Or create a DMG installer
bash create-dmg.sh
```

## Project Structure

```
lite-edit/
├── Package.swift
├── build.sh
├── Sources/
│   ├── LiteEditCore/    # Foundation document, workspace, commands, events, and persistence
│   ├── LiteEditSyntax/  # Foundation regex rules and UTF-16 token spans
│   ├── LiteEditEditor/  # AppKit/TextKit editor, shortcuts, gutter, and decorations
│   └── LiteEditApp/     # App entry point, window coordinator, UI, Explorer, and Quick Open
└── Tests/
    ├── CoreTests/
    ├── SyntaxTests/
    └── EditorTests/
```

SwiftPM links all four targets into the `LiteEdit` executable. The package has no external dependencies.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on how to contribute.

## License

[MIT](LICENSE)
