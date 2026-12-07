# MyGo upstream

This tree comes from [MyGo v1.0.0-beta.2](https://github.com/egoist/mygo/tree/5a4a5d184b8baa1fe4917e4c28d6000d839cf873), commit `5a4a5d184b8baa1fe4917e4c28d6000d839cf873`.

- `internal/darwin/surface.go` offers Command-period to the focused native content through `performKeyEquivalent:` before AppKit's Escape fallback.
- `cmd/mygo/build.go` runs `xcrun strip -S` on the staged Ghostty dylib in production arm64 and universal macOS bundles before signing.
- `ui/image.go` keeps SVG text out of `Painter.Icon`'s shape mask. Beta.2 calls the window's text shaper from inside `System.Mask`, which holds the same mutex as `System.Shape` and deadlocks on an SVG with text. `Painter.Image` still shapes and renders SVG text. Lidelle's `TestMarkdownMathDrawsItsText` exercises both paths.
- `ui/scrollstate.go`, `ui/scrollto.go` and `ui/textedit_paint.go` route `TextArea` scroll tracking and programmatic requests to its text viewport. Beta.2 reads the surrounding box, whose scroll extent and offset stay at zero when the text moves. This broke synchronized merge panes and made a paged editor cross into another window on each wheel turn.
- `ui/engine.go` and `ui/hooks.go` preserve native text-area painting and wheel scrolling when a caller installs a custom background painter or scroll handler. Lidelle uses those hooks in paged files and merge panes.
- `i18n/catalog.go` reads the source messages once and parses each only when requested. Missing and invalid messages still fall back to the next catalog.
- `ui/caret.go` lets a window choose its native caret blink duration. Lidelle's workbench uses its existing editor idle interval.
- `plugin.go` allows Go-only plugin setup without linking the reflective IPC binder. Lidelle uses this for its native updater.
