# MyGo upstream

This tree comes from [MyGo v1.0.0-beta.2](https://github.com/egoist/mygo/tree/5a4a5d184b8baa1fe4917e4c28d6000d839cf873), commit `5a4a5d184b8baa1fe4917e4c28d6000d839cf873`.

- `internal/darwin/surface.go` offers Command-period to the focused native content through `performKeyEquivalent:` before AppKit's Escape fallback.
- `cmd/mygo/build.go` runs `xcrun strip -S` on the staged Ghostty dylib in production arm64 and universal macOS bundles before signing.
