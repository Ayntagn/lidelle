# Contributing

## Development

```sh
scripts/dev.sh                                              # run Lidelle Dev with live reload, with its own settings
scripts/test.sh                                             # the tests, cmd/lidelle's over every core, as CI runs them
scripts/test.sh -full                                       # and the tests that start a shell
RUN=TestMerge scripts/test.sh                               # only cmd/lidelle's tests whose names match
sh scripts/lint.sh                                          # gofmt, go vet, staticcheck, CHANGELOG.md, source tests
sh scripts/lint.sh --install-hook                           # run it on each commit and push, and check messages
go test ./...                                               # headless UI tests, one after another
go test -short ./...                                        # skip the tests that start a shell
go test -short -run XXX -bench Frame ./cmd/lidelle            # benchmark an editor frame
scripts/screenshots/shoot.sh                                # redraw the README screenshots
go run ./tools/icongen                                      # regenerate icons from resources/icon.png
```

`scripts/screenshots/shoot.sh` takes every feature, in dark and light, into `build/screenshots/raw`, frames them on
gradients in `build/screenshots/framed`, and puts the README's, 1600 pixels wide, in `docs/screenshots`. It needs
macOS, Python with Pillow and `pngquant`. To take one feature's shots, run
`FSHOTS=<dir> go test -run TestFeatColumns ./cmd/lidelle`.

## Pull requests

Describe a pull request with the headings of [the template](.github/pull_request_template.md). The PR description
check asks for words under ELI5, What Changed, Why, Testing and AI Disclosure, and leaves the other sections to you.
It fails without blocking the merge, says in its summary what to add, and runs again when you edit the description.
Drafts are not checked until they are ready for review. To run its tests:
`node --test .github/pr-description/check.test.mjs`.

## Releasing

Write the release notes under `## Unreleased` in `CHANGELOG.md`, as [AGENTS.md](AGENTS.md) describes, and commit them, then:

```sh
scripts/bump.sh patch owner/repository    # or minor, major, or a version such as 1.2.0
```

Set `origin` to the Lidelle repository that will publish the release. The script sets the version in `mygo.json`,
renames `## Unreleased` to `## <version>` in `CHANGELOG.md`, commits and tags `v<version>`, and pushes `main` and
the tag. The [Release workflow](.github/workflows/release.yml) builds macOS (arm64 and Intel, signed and notarized),
Windows and Linux, uploads the artifacts, and publishes the release.

With an `updates` configuration for the Lidelle release feed in `mygo.json`, the workflow also uploads signed update
artifacts. Apps built with that feed check it every hour and show new versions in the status bar or update menu.

The workflow needs these repository secrets:

| Secret | What |
|---|---|
| `MYGO_UPDATER_PRIVATE_KEY` | The key from `go tool mygo keygen`, required for a configured update feed |
| `MACOS_CERTIFICATE` | the Developer ID Application certificate and its key, as a base64 `.p12` |
| `MACOS_CERTIFICATE_PASSWORD` | the password of the `.p12` |
| `APPLE_ID`, `APPLE_TEAM_ID` | the Apple ID of the developer account, and its team ID |
| `APPLE_APP_PASSWORD` | an app-specific password of the Apple ID, from account.apple.com |

Local builds stay signed ad hoc; only the workflow signs with the Developer ID. Windows builds are not signed.

After publishing, the workflow downloads both signed disk images and writes `Casks/lidelle.rb` with their version,
SHA-256 checksums and release repository. The first release uses `Casks/lidelle.rb.in` as its template. The
repository must allow GitHub Actions to commit the cask to `main`. To retry an update locally, run
`sh scripts/update-homebrew.sh <version> <owner/repo>` and commit the cask.

Pull `main` after a release before running `scripts/bump.sh` again; the workflow commits the updated cask.
