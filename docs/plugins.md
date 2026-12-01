# Lidelle plugins

Lidelle ships seven built-in SwiftPM plugins. Explorer, Project Search, Source Control, Language Support, Media & Preview, Shell Integration, and Review Window each have their own target and can be omitted independently at build time. Trigger metadata registers commands and views before their implementations load. User plugins declare commands in a local JSON manifest and load when you first run one of those commands.

## Lifecycle and dependencies

Open **Settings → Plugins** to enable or disable plugins and see their state. A plugin starts **Cold**, moves through **Activating**, and shows **Active** with the time spent creating and activating its instance. A failed activation appears as **Failed** with details in the badge tooltip. An enabled plugin can retry on its next invocation.

Required plugins activate first in the same scope. A missing or disabled requirement or a dependency cycle blocks activation. Disabling, unloading, or removing a required plugin also deactivates plugins that depend on that instance. Enablement is saved across launches.

**Unload Idle Plugins** returns idle instances to **Cold** and preserves enablement. Lidelle also unloads idle instances on critical memory pressure. Visible previews and sidebar panels, open review windows, CLI wait streams, and running language servers keep their corresponding plugins active.

## Install a user plugin

Use **Open Plugins Folder…** from the command palette to open `~/Library/Application Support/Lidelle/Plugins`. Create one subdirectory per plugin and save its manifest as `plugin.json`. Use **Reload External Plugins** after adding, editing, or removing a manifest. Discovery reads manifests without starting their executables. When invoked, a command runs with your user permissions.

### Manifest schema v1

| Field | Type | Meaning |
| --- | --- | --- |
| `schemaVersion` | Integer | Required. Use `1`. |
| `id` | String | Required, unique across plugins. Start with an ASCII letter or digit. Remaining characters can also include dots, underscores, and hyphens. Built-in IDs are reserved. |
| `title`, `version` | String | Required, nonempty display title and release version. |
| `summary` | String | Optional description in Settings. |
| `enabledByDefault` | Boolean | Defaults to `true`. A saved Settings choice takes precedence. |
| `requires` | Array of strings | Required plugin IDs. Defaults to an empty array. |
| `supportsIdleUnload` | Boolean | Defaults to `true`. Set to `false` to keep an active instance loaded during idle unload. |
| `commands` | Array of objects | Required, with at least one command. Each command uses the fields below. |

| Command field | Type | Meaning |
| --- | --- | --- |
| `id` | String | Required, unique within the manifest. Use letters, digits, underscores, or hyphens, starting with a letter or digit. The palette ID is `ext.<pluginID>.<commandID>`. |
| `title` | String | Required, nonempty command label. |
| `keywords` | Array of strings | Optional search terms for the palette. |
| `executable` | String | Required. Use an absolute executable path, a relative path within the plugin folder, or a binary name on `PATH`. A bare name resolves in the plugin folder first. Relative paths cannot traverse `..` or follow a symlink outside the plugin folder. |
| `arguments` | Array of strings | Defaults to an empty array. Each string is passed as one argument. |
| `languages` | Array of strings | Optional document language identifiers such as `go`, `swift`, `json`, or `plainText`. An empty array matches any context. |
| `input` | String | `none` (default), `selection`, or `document`. The selected mode sends UTF-8 text to standard input. |
| `output` | String | `drawer` (default), `replaceSelection`, `replaceDocument`, or `review`. |
| `timeoutSeconds` | Number | Defaults to 10 seconds. Values are clamped to 1–60 seconds. |

The manifest is limited to 64 KiB. Commands run in the workspace root, the current file’s directory if there is no workspace, or the plugin directory if there is neither. Lidelle supplies `LIDELLE_FILE`, `LIDELLE_WORKSPACE`, `LIDELLE_LANGUAGE`, `LIDELLE_LINE`, `LIDELLE_COLUMN`, and `LIDELLE_PLUGIN_DIR`. Unavailable file, workspace, and language values are empty. Line and UTF-16 column numbers start at 1.

Standard output and standard error share a 4 MiB limit. Timeout, overflow, disabling, unloading, and reloading a changed manifest cancel the command. `drawer` displays the output and exit status. `review` opens standard output in a read-only Review Window and uses the Output drawer if Review Window is unavailable. The replacement modes require a successful exit and valid UTF-8. Lidelle applies the replacement as one Undo step if the original document and revision are still current.

### Sort selected lines

Save this as `sort-lines/plugin.json`. Select the lines to sort and run **Sort Selected Lines**.

~~~json
{
  "schemaVersion": 1,
  "id": "com.example.sort-lines",
  "title": "Sort Lines",
  "version": "1.0.0",
  "summary": "Sort selected lines alphabetically.",
  "commands": [
    {
      "id": "sortSelection",
      "title": "Sort Selected Lines",
      "keywords": ["sort", "lines"],
      "executable": "/usr/bin/sort",
      "input": "selection",
      "output": "replaceSelection"
    }
  ]
}
~~~

### Run Go tests

Save this as `go-test/plugin.json`. Open a Go module as the workspace and run **Go Test Workspace**. Set `executable` to the full path to `go` if it is installed outside the usual search directories.

~~~json
{
  "schemaVersion": 1,
  "id": "com.example.go-test",
  "title": "Go Test Workspace",
  "version": "1.0.0",
  "summary": "Run go test ./... in the open workspace.",
  "commands": [
    {
      "id": "goTest",
      "title": "Go Test Workspace",
      "keywords": ["go", "test"],
      "executable": "go",
      "arguments": ["test", "./..."],
      "input": "none",
      "output": "review",
      "timeoutSeconds": 60
    }
  ]
}
~~~
