# DshBar plugin for DeepSeek Harness

A read-only Harness plugin that publishes one private status snapshot per live top-level session for
the DshBar menu bar app. It ships inside DshBar.app and is installed only when you ask; it is not on
npm. [docs/harness-plugin.md](https://github.com/riesbri/dshbar/blob/main/docs/harness-plugin.md)
describes the design and threat model.

It supports DeepSeek Harness **0.3.0-rc.4**, **0.3.0-rc.5** and **0.4.0-alpha.1**.
`dsh plugin` refuses other versions. The headless, SDK, Web and ACP frontends and the Desktop host are
tested. The packaged Desktop app is not.

```
Harness host ─ session/event, agent/status, agent/assistant-stream ─▶ plugin (src/)
                                                                        │ one short-lived run per publication
                                                                        ▼
                                                     dshbar-status-writer (native helper)
                                                                        │ openat/renameat, 0700/0600, no ACL
                                                                        ▼
                         ~/Library/Caches/dsh-status-v2/<pid>-<sec>-<usec>-<key>.json ─▶ DshBar
```

## Install, upgrade and uninstall

Choose **Connect** next to DeepSeek Harness in the DshBar popover, or run:

```sh
/Applications/DshBar.app/Contents/Resources/install-harness-plugin.sh
/Applications/DshBar.app/Contents/Resources/install-harness-plugin.sh --uninstall
```

For the Desktop app, open it once and quit it before you run the installer. Run the installer again
after replacing DshBar.app, then restart Harness. From a source checkout, run
`./build-app.sh` first and pass `--app .build/DshBar.app` to `scripts/install-harness-plugin.sh`.
`INSTALL.txt` describes the options, the default locations and what happens when an upgrade fails.

## Requirements

The plugin does nothing unless all of these hold:

- it runs on macOS;
- `config.enabled` is not `false`;
- the helper path is absolute and canonical (no symlink anywhere in it; `.build/debug` is a symlink);
- the helper is an executable regular file owned by you or root, writable by neither group nor others;
- every directory above it is owned by you or root and not world-writable. Group-writable directories
  are accepted only when owned by root, such as `/Applications` (admin group).

ACLs on the helper are not checked, and same-user tampering is out of scope. See the threat model in
[docs/harness-plugin.md](https://github.com/riesbri/dshbar/blob/main/docs/harness-plugin.md#threat-model).

For a one-off run without installing, use an overlay:
`dsh --profile headless --patch overlay.yml …`, where `overlay.yml` contains an `- insert:` row with `name:`
set to the absolute path of `src/index.js`.

## One producer per host

DshBar shows every record it finds. Do not set `DSHLINE_STATUS_EXPORT=1` for a host that runs this
plugin: that variable starts the old exporter in early dshrs builds (then called dshline-rust), and
each session would appear twice. The installer warns when it is set.

## What it publishes (v2 record)

Live fields:

- `state`
- `source`: `harness`
- `compaction_outcome`: `completed`, `failed`, `interrupted` or `unknown`, after a compaction attempt
- `phase_elapsed_ms`
- `tool_label`, `project` (basename only), `model`, `reasoning_effort`
- `context_percent`: provider-measured `pressureTokens / contextWindow` from `tokenMeter`; it is not an estimate.

Turn fields:

- `turn`: the live turn's number. Retained after settlement until the next turn or session disposal.
- `turn_outcome`: `completed`, `aborted`, `error`, `max-tokens`, `interrupted`, `blocked`, `forked`,
  `unknown` or `other`. Only a matched `turn/end` for the live turn, or `agent/status idle` settling a
  turn whose end was missing (as `unknown`), produces one. Stream end, disconnect, disposal, replay
  and child events never settle a root turn.
- `turn_elapsed_ms`: while the turn is active, the current elapsed time; after settlement, frozen at
  `turn_ended_uptime_ms - start`. Stable across writer recovery and republication.
- `turn_ended_uptime_ms`: the `CLOCK_MONOTONIC_RAW` millisecond timestamp of settlement, frozen and
  retained with any outcome.
- `output_tokens`: the sum of provider-reported committed `assistant/message` usage in the turn. It is
  present while the turn is active and after a `completed` settlement only if every committed
  assistant message had valid usage and none was interrupted; otherwise it is omitted, never a
  partial sum. A provider-reported `0` is real. Other settled outcomes omit it.
- `tokens_per_second` + `throughput_kind: "completed_call"`: the most recently completed model call in
  the turn with a valid measured rate (committed, non-interrupted, valid usage, at least 250 ms of
  observed decode). A later call without a valid rate does not erase it. Retained after `completed`
  settlement; other settled outcomes omit it.

Each record also carries:

- `version: 2`
- the host identity: `pid`, `process_start_sec`, `process_start_usec`
- an opaque random `key` inside `instance_id`. The session id is never exported.
- `revision`
- `observed_uptime_ms` on `CLOCK_MONOTONIC_RAW`. The helper checks it against Node's clock at startup.

Never produced:

- `question`: Harness offers no reliable way to observe it.
- `connecting` and `offline`: these are frontend states.
- Prompts, text, reasoning, commands, arguments, results, paths, errors or credentials.

## Tests

```sh
swift build --product dshbar-status-writer
cd plugin && node --test test/*.test.js
```

The end-to-end suites run a real Harness with a mock model server. They need no API key and use an
isolated `DSH_HOME`. Install these packages at one supported version into a scratch folder:

```sh
npm install --prefix "$DSH_PREFIX" @deepseek-ai/dsh@VERSION \
  @deepseek-ai/dsh-llm-mock-server@VERSION @deepseek-ai/dsh-tool-ask-user@VERSION
WORK=$(mktemp -d) node test/integration/keyless.mjs
```

| Suite | Covers | Also needs |
|---|---|---|
| `keyless.mjs` | Headless | |
| `sdk-two-roots.mjs` | SDK with two sessions and a subagent | |
| `acp.mjs` | ACP over stdio | |
| `web.mjs` | Web UI | Chrome |
| `desktop.mjs` | The installer, then the Desktop host and its Web UI | Chrome, and `DSH_DESKTOP_SOURCE`, a Harness checkout at the matching tag |
| `install.mjs` | The installer, in the managed and Desktop layouts | `pnpm` |

Export `DSH_PREFIX` first, and give each run a new `WORK` folder. `DSHBAR_CHROME` sets another Chrome
executable.
