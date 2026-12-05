<p align="center">
  <img src="resources/icon.png" width="128" height="128" alt="Lidelle icon">
</p>

<h1 align="center">Lidelle</h1>

<p align="center">A small, fast code editor written in Go. It draws a native UI on the GPU with
<a href="https://github.com/egoist/mygo">MyGo</a>, with no webview and no Electron.</p>

![Lidelle with two editor panes and a terminal](docs/screenshots/hero.png)

## Features

- **Editor:** tabs, Chroma syntax highlighting, indent guides, sticky scroll, breadcrumbs and word wrap
- **Smart editing:** auto-indent, auto-closing brackets and quotes, line commands, and per-tab undo
- **Vim mode:** normal, insert and visual modes, with motions, operators, text objects, counts and `.`, registers,
  macros, marks, search, and `:` commands as `:s`, `:g` and `:normal`
- **Panes:** nest horizontal and vertical splits, drag tabs to any edge, and switch between recently used tabs
- **Inspector:** filter the document outline, view file and buffer details, and see the shortcuts in effect
- **Explorer:** a live file tree that follows the disk and dims Git-ignored files
- **Quick open:** fuzzy file search, go to line (`:42`), go to symbol (`@`) and a command palette (`>`, ⇧⌘P)
- **Find and replace:** case, whole-word and regex matching, searched in the background in large files
- **Search:** find and replace across the folder's files (⇧⌘F, ⇧⌘H), with files to include and exclude, and a
  preview of each replacement
- **Git:** a source control view to stage, commit, amend, undo, pull and push, every change in one diff, folded
  around the changes, inline or side by side, a graph of the commits with their branches and tags, each with its own
  diff, gutter marks that revert or stage a change, branches and blame
- **GitHub:** a sidebar view of the issues and pull requests open, issues read and commented on in tabs, a pull
  request's conversation, changes, commits and checks in one tab, reviewed and merged from there, **Work on
  Issue** that hands an issue to an agent in a worktree of its own, and review threads sent to an agent as notes
- **Terminal:** Ghostty's emulator (libghostty-vt), in the bottom panel, at a side of the window, or in a tab
- **Remote SSH:** open a folder on another machine with the system's `ssh`, nothing installed there: the Explorer,
  search, Git and terminals run on the host, and its ports forward to this machine
- **Image viewer:** PNG, JPEG, GIF, WebP and BMP
- **Previews:** a live preview of Markdown, SVG and Mermaid beside the source (⇧⌘V), with the Markdown's Mermaid
  blocks drawn as diagrams and its LaTeX math as formulas
- **Windows:** a window per folder or every folder in one window as project tabs, a welcome page with the recent
  folders and hosts, Switch Recent Project (⌃⌘P), and a `lidelle` shell command that opens files at a line, compares them, waits
  for them to close and runs any command
- **Themes:** Lidelle Dark, Lidelle Light, Ayu Light, Arcaea (Tairitsu), GX Charcoal, The Matrix with digital rain and the
  White Rabbit, Purple Gold, the Halloween themes
  Jack-o'-Lantern, Witch's Brew and Blood Moon, GTA VI with wanted stars, and Claude, Qoder, Grok Bot and Cursor, each in light and dark
- **Auto save,** and every window reopened as you left it, with its columns, tabs and carets
- **Settings:** a settings window with search and a keyboard shortcuts editor, over JSON files applied as you save
  them, with the code's and the terminal's fonts, weight, ligatures and line height, keyboard shortcuts in VS Code's
  format, and a folder's own settings in `.lidelle/settings.json` (see [docs/SETTINGS.md](docs/SETTINGS.md))
- **AI commit messages:** signed in, write the commit message from the changes with Mon's AI gateway
- **Settings sync:** sign in with GitHub or Google, and your settings and keyboard shortcuts follow you between machines
- **Plugins:** JavaScript or TypeScript with no build step, run in Lidelle's own engine: commands, views, previews,
  formatters, diagnostics, themes, snippets and language servers, on SSH folders too (see [docs/PLUGINS.md](docs/PLUGINS.md))

See [docs/FEATURES.md](docs/FEATURES.md) for the details, [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a tour of the
source and how fast it runs, and [CONTRIBUTING.md](CONTRIBUTING.md) to build, test and release Lidelle.

## Tour

<table>
  <tr>
    <td width="50%"><b>Columns</b>: split the editor and drag tabs between columns<br>
      <a href="docs/screenshots/columns.png"><img alt="Two columns of Go source" src="docs/screenshots/columns.png"></a></td>
    <td width="50%"><b>Vim mode</b>: motions, operators, text objects and visual mode<br>
      <a href="docs/screenshots/vim-visual.png"><img alt="Lines selected in Vim's visual mode" src="docs/screenshots/vim-visual.png"></a></td>
  </tr>
  <tr>
    <td><b>Peek a change</b>: click a gutter mark to see the lines at HEAD, then revert or stage them<br>
      <a href="docs/screenshots/change-peek.png"><img alt="A change peeked from the gutter" src="docs/screenshots/change-peek.png"></a></td>
    <td><b>Side-by-side diff</b>: every change in one tab, with changed words tinted<br>
      <a href="docs/screenshots/scm-diff-split.png"><img alt="Source control with a side-by-side diff" src="docs/screenshots/scm-diff-split.png"></a></td>
  </tr>
  <tr>
    <td><b>Commit graph</b>: branches, tags and merges, and each commit's changes in a tab<br>
      <a href="docs/screenshots/commits.png"><img alt="The commit graph and a commit's diff" src="docs/screenshots/commits.png"></a></td>
    <td><b>Markdown preview</b>: live beside the source<br>
      <a href="docs/screenshots/markdown-preview.png"><img alt="A Markdown file and its preview" src="docs/screenshots/markdown-preview.png"></a></td>
  </tr>
  <tr>
    <td><b>Terminal</b>: Ghostty's emulator in the panel or, here, in a tab<br>
      <a href="docs/screenshots/terminal-tab.png"><img alt="A terminal in a column beside the code" src="docs/screenshots/terminal-tab.png"></a></td>
    <td><b>Command palette</b>: every command by name, with its shortcut<br>
      <a href="docs/screenshots/command-palette.png"><img alt="The command palette" src="docs/screenshots/command-palette.png"></a></td>
  </tr>
  <tr>
    <td><b>Search in files</b>: as you type, with each match in context<br>
      <a href="docs/screenshots/search.png"><img alt="Search across the folder's files" src="docs/screenshots/search.png"></a></td>
    <td><b>Project tabs</b>: every folder in one window, on a rail<br>
      <a href="docs/screenshots/project-tabs.png"><img alt="Projects on a rail at the left of the window" src="docs/screenshots/project-tabs.png"></a></td>
  </tr>
  <tr>
    <td><b>Remote SSH</b>: the Explorer, Git, search and terminals on the host, and its ports here<br>
      <a href="docs/screenshots/remote-window.png"><img alt="A folder open on an SSH host" src="docs/screenshots/remote-window.png"></a></td>
    <td><b>The Matrix</b>: one of the themes, with the whole window in the code's font<br>
      <a href="docs/screenshots/theme-matrix.png"><img alt="The Matrix theme" src="docs/screenshots/theme-matrix.png"></a></td>
  </tr>
</table>

## Build from source

Requires Go 1.27.3 or later. From the repository, run:

```sh
go run ./cmd/lidelle ~/some/project
CGO_ENABLED=0 go tool mygo build
```

- **macOS** requires macOS 13 or later. Open `build/darwin-arm64/Lidelle.app` on Apple Silicon or
  `build/darwin-amd64/Lidelle.app` on Intel. **File → Install 'lidelle' Command** adds the shell command.
- **Linux** requires GTK 3. The build produces a Debian package and archive under `build/linux-<arch>/`.
- **Windows** produces an executable and, with NSIS available, an installer under `build/windows-<arch>/`.

See [CONTRIBUTING.md](CONTRIBUTING.md) for development and testing.

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| ⌘P / ⇧⌘O / ⌃G | Quick open / go to symbol / go to line |
| F12 or ⌘-click / ⌃- / ⌃⇧- | Go to definition / go back / go forward |
| ⌘K ⌘I | Show hover; again to scroll it with the arrows |
| ⌘F / ⌥⌘F / ⌘G | Find / replace / next match |
| ⇧⌘F / ⇧⌘H | Find in files / replace in files |
| ⌘S / ⇧⌘S / ⌥⌘S | Save / save as / save all |
| ⌘O / ⌥⌘O / ⌃⌘P | Open folder / open folder in a new window / switch recent project |
| ⌘N / ⌘W / ⌘1…9 / ⌃Tab | New file / close tab / go to tab / cycle recently used tabs |
| ⇧⌘] / ⇧⌘[ / ⌃⌘1…9 | Next / previous / go to project, with project tabs |
| ⌘\\ / ⌥⌘\\ / ⌥⌘→ / ⌥⌘← | Split right / split down / next pane / previous pane |
| ⌥⌘I / ⌘J | Toggle Inspector / toggle panel |
| ⌘B / ⌃\` / ⌃⇧\` | Toggle sidebar / toggle terminal panel / new terminal |
| ⌘Z / ⇧⌘Z | Undo / redo |
| Tab / ⇧Tab, ⌘] / ⌘[ | Indent / outdent |
| ⌘/ | Toggle line comment |
| ⌥↑ / ⌥↓, ⇧⌥↑ / ⇧⌥↓ | Move line / copy line |
| ⇧⌘K / ⌘↵ / ⇧⌘↵ | Delete line / insert line below / insert line above |
| ⌘L / ⇧⌘\\ | Select line / go to bracket |
| ⌘= / ⌘- / ⌘0 | Zoom the whole window in / out / reset |
| ⇧⌘V | Toggle SVG preview |
| ⌥Z | Toggle word wrap for the current tab |

## Privacy

Usage reporting requires a configured Umami collector and can be turned off with `usageStats`. Manual problem
reports go to your clipboard. See [docs/PRIVACY.md](docs/PRIVACY.md).

## License

[MIT](LICENSE)
