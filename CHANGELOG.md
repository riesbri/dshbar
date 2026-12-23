# Changelog

## 0.3.1 (2026-12-23)

### Fixed

- The Harness installer now reaches the DeepSeek Harness Desktop app, which uses its own profile.
- Agents connected from a downloaded app work: macOS no longer blocks the helper that the installers copy.
- Uninstalling or reinstalling the Claude Code status line companion no longer overwrites a `statusLine` you changed yourself.
- A killed status line helper no longer leaves Claude's session data in a temporary file.
- **Hide project name** now also covers turn history and the CLI.
- The widget no longer reloads continuously while a session is active.
- Records of crashed Claude Code and Codex sessions are removed when a new session starts.
- A stuck lock can no longer hold up an agent's hook for more than about a second.
- Text from remote hosts can no longer send control sequences to your terminal.
- "Today" in turn history rolls over at midnight.
- `dshbar preferences import` takes effect in a running app instead of being overwritten by it.

### Added

- Connect, update and disconnect Codex and DeepSeek Harness from the popover, like Claude Code.
- `install.sh` installs or updates DshBar with one command.
- Support for DeepSeek Harness 0.3.0-rc.5 and 0.4.0-alpha.1, next to 0.3.0-rc.4.

### Changed

- `install-cli.sh` uses `~/.local/bin` when `/usr/local/bin` is not writable, and explains `PATH`.
- `dshbar diagnostics --json` shows your home folder as `~`.
- Release archives include the license, and the build number is derived from the version.

## 0.3.0 (2026-12-22)

- Claude Code and Codex sessions, both opt-in, with one-click connection for Claude Code
- Redesigned popover with native menus
- Opt-in notifications, turn history, update check and launch at login
- `dshbar` command, including remote hosts over SSH
- Desktop widget, global hotkey, diagnostics and Follow Herdr tab
- Requires DeepSeek Harness 0.3.0-rc.4

## 0.2.0 (2026-12-04)

- Harness sessions are read through a bundled Harness plugin, which adds finished-turn results

## 0.1.0 (2026-12-01)

- First version of the menu bar app
