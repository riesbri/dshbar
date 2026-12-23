# Contributing

Bug reports and small pull requests are welcome. Please open an issue before starting anything large.

## Set up

You need macOS 14 or newer and Swift 6, from Xcode or Command Line Tools. The plugin tests also need Node 24.22.3+ (24.x) or 26.13.1+. There are no Swift package or npm dependencies to install.

```sh
./build-app.sh          # writes .build/DshBar.app
./build-app.sh --demo   # quit any other copy first
```

## Test

```sh
swift build --product dshbar-status-writer   # the helper the tests below run
./build-app.sh --test
(cd plugin && node --test test/*.test.js)
sh scripts/test-claude-installer.sh
sh scripts/test-codex-installer.sh
sh scripts/test-homebrew-cask.sh
./build-app.sh && sh scripts/test-cli.sh
./build-app.sh --release 0.0.0-test && sh scripts/test-install.sh DshBar-0.0.0-test-arm64.zip
```

- Use `./build-app.sh --test`, not plain `swift test`. It works around Command Line Tools installs that cannot find the Swift Testing plugin.
- Keep the checkout and `TMPDIR` out of `/tmp`. The plugin refuses helpers below a world-writable directory, and one test checks that.
- The tests use scratch directories. They do not touch your agent settings.

The plugin's end-to-end tests against a real Harness are described in [plugin/README.md](plugin/README.md#tests).

## Layout

| Path | Contents |
|---|---|
| `Sources/DshBar` | The menu bar app |
| `Sources/DshBarCore` | Reading, selection, presentation, history and CLI logic |
| `Sources/DshBarCLI` | The `dshbar` command |
| `Sources/DshBarStatusWriter` | The helper run by agent hooks and the Harness plugin |
| `Sources/DshBarWidget` | The desktop widget |
| `plugin/` | The DeepSeek Harness plugin |
| `scripts/` | Installers and their tests |

## Ground rules

- DshBar observes. It must not answer, approve, type into or slow down an agent. Hook modes always exit 0.
- Do not store prompts, replies, tool arguments, full paths or raw session IDs. Add a test when you read a new field.
- Leave a value out rather than estimate it.
- No new dependencies, timers or network requests without discussing them first.

## Release

1. Update the version in `Info.plist`, `packaging/widget/DshBarWidget-Info.plist`, `plugin/package.json` and `INSTALL.txt`, and add a `CHANGELOG.md` entry.
2. Merge with green CI, then push a tag such as `v0.3.1`.

The release workflow tests, builds, verifies and publishes the archive. To check an archive locally, run `./build-app.sh --release 0.3.1`.
