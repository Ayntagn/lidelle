# Privacy

When Lidelle sends data and where it goes.

## Usage counts

If `LIDELLE_UMAMI_URL` and `LIDELLE_UMAMI_WEBSITE_ID` are set, Lidelle sends usage counts to that
[Umami](https://umami.is) collector. It sends two events:

| Event    | When                                            | What it holds                                         |
| -------- | ----------------------------------------------- | ----------------------------------------------------- |
| `active` | Once a day while Lidelle is open, with a view of `/` and the version | Lidelle's version, the system, its architecture |
| `update` | The first launch after Lidelle updates            | The version before and after, the system, its architecture |

Each also gives the language of Lidelle's menus. None holds a path, a file's name or contents, a project, a name or your
Mon account. Umami sets no identifier: it tells people apart by a hash of the address and the system, which it changes
each month, and keeps the country and city the address is in, not the address.

To turn it off, set `"usageStats": false` in `settings.json` or in **Settings → General**, or start Lidelle with
`DO_NOT_TRACK=1`. `usage.json` beside the settings holds the day and version of the last count.

## Crash reports

Builds configured for updates or started with `LIDELLE_MON_URL` can send crash logs to Mon. At the next launch
Lidelle asks whether to send the crash log, or sends it immediately if you set `crashReports` to `"always"`.
See [`crashReports`](SETTINGS.md#the-rest).

**Help → Copy Problem Report** copies diagnostic text to your clipboard so you can share it yourself.

## Settings sync

Signed in, your settings and the Git URLs of your plugins sync through your Mon account, without end-to-end encryption.
Whoever can write them could have a plugin installed on your machines, so Lidelle asks before it installs one that sync
brings. See [Settings sync](PLUGINS.md#settings-sync).

## Updates

Builds with a signed update feed check it once an hour.

## Plugins

With `LIDELLE_PLUGIN_INDEX_URL` set, opening a file whose language has no server may refresh the index to offer
a plugin. The request fetches the full index without sending any file details.
