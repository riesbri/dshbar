<div align="center">

<img src="packaging/icons/Ripple.png" width="128" alt="DshBar icon">

# DshBar

**See whether your coding agents are working, done or waiting for you, from the macOS menu bar.**

[Install](#install) · [Usage](docs/usage.md) · [Privacy](#privacy) · [Changelog](CHANGELOG.md)

<img src="docs/demo-approval.png" width="378" alt="DshBar popover in demo mode, showing a session that needs approval">

</div>

DshBar follows local DeepSeek Harness, Claude Code and Codex sessions.

- **At a glance:** the menu bar shows the current state and a timer. Open it for the project, model, context use, speed and output.
- **Several sessions:** the one that needs you comes first, and **Focus** takes you to its terminal.
- **Notifications:** optional alerts when an agent finishes, fails or needs you.
- **Scriptable:** the `dshbar` command prints the same status as text or JSON, also from other machines over SSH.
- **Read-only:** DshBar never answers, approves or types anything for you.

## Supported agents

| Agent | Version | Not shown |
|---|---|---|
| [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) | 0.3.0-rc.4, 0.3.0-rc.5 or 0.4.0-alpha.1 | Questions |
| [Claude Code](docs/claude-code.md) | 2.1.335 or newer | Speed, output |
| [Codex](docs/codex.md) | 0.177.4 or newer | Questions, speed, context |

## Install

DshBar needs macOS 14 or newer on Apple silicon.

**Recommended:** paste this into Terminal.

```sh
curl -fsSL https://raw.githubusercontent.com/riesbri/dshbar/main/install.sh | sh
```

It downloads the latest release, checks it, puts DshBar in your Applications folder and opens it. Run it again to update. You can [read the script](install.sh) first.

DshBar has no window or Dock icon. Look for it in the menu bar.

<details>
<summary>Or download it by hand (macOS shows a warning)</summary>

1. Download `DshBar-<version>-arm64.zip` from [Releases](https://github.com/riesbri/dshbar/releases) and unzip it.
2. Move `DshBar.app` to your Applications folder and open it.
3. macOS blocks the first launch, because the app is not notarized by Apple. Go to **System Settings > Privacy & Security** and choose **Open Anyway**.

</details>

## Connect your agents

Click DshBar in the menu bar. It lists the agents it found, each with a **Connect** button. Restart the agent afterwards.

- **Codex** ignores new hooks until you trust them: run `/hooks` in Codex and approve the DshBar entries.
- **DeepSeek Harness** works with the Desktop app and with [dshrs](https://github.com/riesbri/dshrs), a terminal frontend. DshBar offers to quit and reopen the Desktop app, because it must be closed for the change.

After an update, DshBar shows **Update** next to each agent whose connection needs it. To disconnect an agent, use **Preferences**. Everything can also be [done from a terminal](INSTALL.txt).

## Command line

```sh
/Applications/DshBar.app/Contents/Resources/install-cli.sh

dshbar status                      # the session that needs you most
dshbar guard --fail-if approval    # exits 3 if an agent is waiting for approval
```

See the [CLI reference](docs/cli.md) for every command and the JSON format.

## Privacy

Status stays on your Mac, in files only your account can read. DshBar stores states, timings, token counts, model names and project folder names. It never stores prompts, replies, tool input or output, or full paths.

The app goes online only for update checks, which are off by default, and for Homebrew upgrades you start yourself. The `dshbar` command connects only to hosts you pass with `--remote`.

## Development

```sh
./build-app.sh           # build .build/DshBar.app
./build-app.sh --demo    # build and run with simulated sessions
./build-app.sh --test    # run the Swift tests
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full setup and [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

[MIT](LICENSE). DshBar is an independent project, not affiliated with or endorsed by DeepSeek, Anthropic, OpenAI or Apple.
