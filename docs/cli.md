# `dshbar` command line

`dshbar` prints the same status as the menu bar app, for scripts, prompts and other machines. It reads the status files directly, so the app does not need to be running.

## Install

```sh
/Applications/DshBar.app/Contents/Resources/install-cli.sh
```

This links `dshbar` into `/usr/local/bin`, or into `~/.local/bin` if that is not writable, and tells you if the folder is not on your `PATH`. Use `--bin DIR` for another folder, `--app PATH` if DshBar is not in Applications, and `--uninstall` to remove the link. An existing `dshbar` from another program is never replaced.

## Commands

### `dshbar status [--json] [--remote HOST]...`

Shows one live session: its state, project, model and metrics. It picks the session the same way as the app's [Automatic mode](usage.md#which-session-is-shown), including the focused Herdr tab. It cannot know about a manual choice in the app, and a turn that has just finished gets no priority.

### `dshbar sessions [--json]`

Lists every live session.

### `dshbar guard --fail-if CONDITION [--json] [--remote HOST]...`

Exits with code `3` if any live session matches the condition:

| Condition | Matches |
|---|---|
| `approval` | A session waiting for approval or input |
| `error` | A finished turn with any result other than completed |
| `attention` | A session waiting for approval or input, or a turn that finished in the last 8 seconds |

### `dshbar history [--json] [--range today|7d|30d|90d|all]`

Lists recorded turns, oldest first, with a summary. The default range is `all`. Ranges use calendar days in your time zone, and `7d` includes today. This needs [turn history](usage.md#turn-history), which is off by default.

### `dshbar diagnostics [--json]`

Shows where DshBar looks for sessions, how many records it accepted or rejected and why, and the size of the turn history. It contains no session details.

### `dshbar preferences export|import [--file PATH]`

Exports or imports your preferences as JSON, for example for dotfiles. Without `--file` it uses standard output and input. A running app applies an import at once.

```json
{
  "version": 1,
  "preferences": {
    "version": 1,
    "menuLabelStyle": "stateAndTimer",
    "showSpeed": true,
    "showOutput": true,
    "showContext": true,
    "hideProjectName": false,
    "attentionWindowSeconds": 8,
    "followHerdrTab": true,
    "notifyOnCompletion": false,
    "notifyOnFailure": false,
    "notifyOnApproval": false,
    "notificationSound": false,
    "historyEnabled": false
  }
}
```

An import is checked as a whole: unknown keys, wrong types, other versions or more than 64 KB are refused, and nothing changes. Missing keys get their default. Launch at login, update checks and dismissed prompts belong to one Mac, so they are neither exported nor accepted.

## Remote hosts

`status` and `guard` can ask other machines over SSH. Repeat `--remote` for several hosts:

```sh
dshbar status --remote buildbox --remote laptop
```

Install `dshbar` on each host first, on the `PATH` that non-interactive SSH sessions use. DshBar uses your existing SSH setup and never asks for a password, forwards your agent or opens a port.

Each host has 5 seconds to answer and is reported separately, so one failure does not hide the others. A host applies its own **Hide project name** setting.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success / clean guard check (also `sessions` and `diagnostics` with no sessions, and `history` even when empty) |
| `1` | Usage or argument error |
| `2` | No live sessions (`status` only) |
| `3` | Guard tripped |
| `4` | One or more remote hosts failed (`--remote` only) |

These codes and JSON `schema_version: 1` are stable.

## JSON schema (version 1)

All JSON output is a single object with `"schema_version": 1`, pretty-printed
with sorted keys. Top-level `session` is explicitly `null` when no session
matches; optional fields inside a snapshot or presentation that have no value
are omitted. A session object is:

```json
{
  "snapshot": { "...": "the decoded v1/v2 Snapshot record fields (snake_case)" },
  "presentation": {
    "label": "Needs approval",
    "state": "approval",
    "outcome": null,
    "outcome_label": null,
    "project": "Demo Project",
    "model": "Demo Model",
    "reasoning_effort": null,
    "tool_label": null,
    "menu_label": "Approval",
    "profile_title": "Demo Project",
    "profile_detail": "Demo Model",
    "metrics": [
      { "kind": "elapsed", "label": "Turn elapsed", "value": "4s", "text": "4s", "available": true }
    ]
  },
  "picker_label": "Demo Project",
  "selected": true
}
```

`status --json`:

```json
{ "schema_version": 1, "session_count": 1, "session": { "...session object..." } }
```

`sessions --json`:

```json
{ "schema_version": 1, "count": 1, "sessions": [ { "...session object..." } ] }
```

`guard --json`:

```json
{ "schema_version": 1, "condition": "approval", "tripped": true, "session_count": 1, "session": { "...session object..." } }
```

`diagnostics --json`:

```json
{
  "schema_version": 1,
  "app_version": "0.3.0",
  "live_sessions": 1,
  "environment_export_conflict": false,
  "sources": [
    {
      "identifier": "v2",
      "location": "~/Library/Caches/dsh-status-v2",
      "available": true,
      "scanned": 2,
      "accepted": 1,
      "rejected_total": 1,
      "rejected": { "dead_process": 1 },
      "scanned_at_ms": 123456,
      "last_scan": "1s ago"
    }
  ],
  "history": { "rows": 2, "bytes": 512 }
}
```

`history --json`:

```json
{
  "schema_version": 1,
  "range": "today",
  "count": 2,
  "turns": [
    {
      "ended_at_ms": 1798999200000,
      "outcome": "completed",
      "duration_ms": 4000,
      "output_tokens": 120,
      "speed": 42.5,
      "model": "Model One",
      "project": "Alpha"
    },
    {
      "ended_at_ms": 1799001000000,
      "outcome": "error",
      "duration_ms": 2000
    }
  ],
  "summary": {
    "turns": 2,
    "errors": 1,
    "median_duration_ms": 3000,
    "output_tokens": 120
  }
}
```

Optional turn fields (`duration_ms`, `output_tokens`, `speed`, `model`, `project`)
and optional summary fields (`median_duration_ms`, `output_tokens`) are omitted
when unavailable. Turns are ordered oldest first (store insertion order).
There is no key hash, session ID, path beyond the project basename, or content
in this schema.

`status --json --remote ...`:

```json
{
  "schema_version": 1,
  "remote": true,
  "hosts": [
    { "host": "buildbox", "ok": true, "schema_version": 1, "session_count": 1, "session": { "...session object..." } },
    { "host": "laptop", "ok": true, "schema_version": 1, "session_count": 0, "session": null },
    { "host": "down", "ok": false, "error": "unreachable or SSH failure: ..." }
  ]
}
```

`guard --json --remote ...` adds `condition` and `tripped`, and `tripped` for each host that answered.

## Environment variables

These are meant for tests and isolated runs:

| Variable | Overrides |
|---|---|
| `DSHBAR_STATUS_DIR` (or `DSHBAR_STATUS_V2_DIR`) | The status folder. Used alone, it also turns off the older v1 folder |
| `DSHBAR_STATUS_V1_DIR` | The older v1 status folder |
| `DSHBAR_PREFERENCES_SUITE` | The preferences domain, `dev.dshline.dshbar` |
| `DSHBAR_HISTORY_DIR` | The turn history folder |
