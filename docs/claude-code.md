# Claude Code sessions in DshBar

DshBar can show Claude Code sessions next to your other agents. Support is optional and off until you install it. It works through [Claude Code hooks](https://code.claude.com/docs/en/hooks): Claude Code runs a small DshBar helper at each step of a session, and the helper writes a private status record that DshBar reads.

The helper only observes. It never approves, answers or blocks anything. It always exits 0 with no output, even on bad input, because a non-zero exit from a hook can block Claude Code.

## What you get

| Shown | Not available |
|---|---|
| Working, tool, generating, compacting | Output tokens and speed |
| Approval and question prompts | Separate waiting or thinking states (shown as working) |
| Done, interrupted, error, limit reached | Blocked outcome |
| Project folder name, model, effort, turn time | Several parallel tools at once |
| Context percentage, with an [extra opt-in](#context-percentage) | |

## Requirements

Claude Code **2.1.335 or newer**. The installer refuses older versions without changing any file, because status would be wrong rather than just incomplete:

- Before 2.1.335 there is no `Interrupt` hook, so a turn stopped with Esc would look active until the next event.
- Before 2.1.214 hooks do not receive `CLAUDE_PID`, so the helper cannot verify which process it belongs to.
- Before 2.1.145 `Stop` does not report background work, so a turn could show Done too early.

## Install

**From the app.** When DshBar finds a supported Claude Code that is not connected, the popover offers **Connect**. Nothing is edited until you click it. **Not now** hides the offer; **Preferences > Connect Claude Code** stays available.

DshBar looks for `claude` on its `PATH` and in the usual install locations. Set `DSHBAR_CLAUDE` in the app's environment to point it elsewhere.

**From a terminal.**

```sh
/Applications/DshBar.app/Contents/Resources/install-claude-code-hooks.sh
```

The release archive contains the same script. Restart Claude Code afterwards.

| Option | Default |
|---|---|
| `--app PATH` | The app containing the script, then `/Applications/DshBar.app`, then a local build |
| `--helper PATH` | The helper inside that app |
| `--claude PATH` | `claude` on `PATH` |
| `--settings PATH` | `${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json` |
| `--support-dir PATH` | `$DSHBAR_SUPPORT_DIR`, or `~/Library/Application Support/DshBar` |
| `--statusline off\|wrap\|replace` | `off`; see [Context percentage](#context-percentage) |
| `--uninstall` | Remove DshBar's hooks |

### What the installer changes

- It copies the helper to `~/Library/Application Support/DshBar/ClaudeHooks/`. Hooks point at that copy, so moving the app does not break them.
- It adds one handler for each of 13 events to `settings.json`. Your own hooks and other settings are kept.
- Before its first change it saves the original as `settings.json.bak`. It never overwrites an existing backup, so that file can be older than your latest settings.
- It writes the file atomically and keeps its permissions. JSON keys are written back in sorted order, so expect a reordered file.
- If the file is not valid JSON, it stops without changing anything.

Claude Code can rewrite `settings.json` while it is running. If the hooks disappear, quit Claude Code and run the installer again.

Hooks do not run when `disableAllHooks` or `allowManagedHooksOnly` is set. The installer warns if it can see either one, but it may not be able to read settings managed by your organization.

## Upgrade

Replace DshBar.app, then click **Refresh** when the popover offers it, or run the installer again. This updates the helper copy.

## Uninstall

Use **Preferences > Disconnect Claude Code**, or:

```sh
/Applications/DshBar.app/Contents/Resources/install-claude-code-hooks.sh --uninstall
```

Then restart Claude Code. Only DshBar's handlers are removed. If the status line companion is still in place, your previous `statusLine` is restored; if you have changed `statusLine` since, your current value is kept.

The helper copy stays on disk, because another Claude settings file may still use it. The script prints its path so you can delete it.

## How events map to status

"Root" means the main session rather than a subagent.

| Event | Status |
|---|---|
| `SessionStart` | Ready, with the previous turn cleared. After a compaction, stays compacting |
| `UserPromptSubmit` (root) | Working; starts a new turn |
| `PreToolUse` (root) | Tool, labelled Bash, Read, Edit, Search or Tool |
| `PreToolUse` for `AskUserQuestion` | Question |
| `PreToolUse` for `ExitPlanMode` | Approval |
| `PermissionRequest` (root or subagent) | Approval, or question for `AskUserQuestion` |
| `PostToolUse`, `PostToolUseFailure` (root) | Working |
| `PostToolUse`, `PostToolUseFailure` (subagent) | Working, only if an approval or question was showing |
| `MessageDisplay` (root) | Generating, only while a turn is active |
| `PreCompact` | Compacting |
| `PostCompact` | Working if a turn is active, otherwise ready |
| `Stop` with background tasks or scheduled work pending | Working |
| `Stop` with nothing pending | Done |
| `StopFailure` | Error, or limit reached for `max_output_tokens` |
| `Interrupt` | Interrupted |
| `SessionEnd` | Session removed |

Other subagent events are ignored. `MessageDisplay` can arrive after `Stop`, so it never reopens a finished turn.

A killed or crashed session sends no final event. DshBar stops showing it as soon as its process is gone, and the leftover record is deleted the next time a Claude Code or Codex session starts.

## Context percentage

Hooks do not report context use, but Claude Code's status line does. This companion is a separate opt-in because `statusLine` holds only one command.

```sh
# Keep your current status line and add context percentage to DshBar
/Applications/DshBar.app/Contents/Resources/install-claude-code-hooks.sh --statusline wrap
```

- **`wrap`** runs your existing command with the same input and passes its output and exit status through unchanged.
- **`replace`** prints nothing, so your status line goes blank. The installer warns you and saves the original.

The original value is saved under `ClaudeHooks/statusline-state/` for uninstall. If you change `statusLine` later and reinstall with `wrap`, your newer command is wrapped and becomes the saved original.

The figure is `total_input_tokens * 100 / context_window_size`. DshBar does not use Claude Code's `used_percentage`, which since 2.1.336 is measured against the auto-compact window instead of the full one. Missing or invalid numbers are ignored, never estimated.

The companion updates context on sessions that hooks have already recorded. It never creates a session or changes its status.

## Privacy

Everything stays on your Mac. The helper makes no network requests and writes no logs.

**Stored:**

- a one-way hash of the session ID
- process ID and start time
- status, turn count and timings
- the tool label from the table above
- model, effort and the last folder name of the working directory
- context percentage, if enabled

**Used, then discarded:** event name, tool name, reason and error type, whether background work exists, and whether the event came from a subagent.

**Never stored:** prompts, replies, tool inputs and results, transcript contents or paths, full folder paths, session titles, and error details. The helper never opens the transcript. It reads two environment variables, `CLAUDE_PID` and `DSHBAR_STATUS_DIR`.

With `wrap`, your own status line command must receive the full input. The helper passes it through a private temporary file that is unlinked before any data is written, so nothing is left behind if the helper is killed. Your command also inherits Claude Code's environment, as it would without DshBar.

## Session identity

Records live in `~/Library/Caches/dsh-status-v2/`, in a folder only you can read. Each file name combines the Claude Code process ID, its start time and 16 hex characters of `sha256("claude:" + session_id)`. DshBar checks the process ID and start time, so a reused process ID cannot revive an old session.

`CLAUDE_PID` must name a live ancestor of the helper; any other value is rejected. The status line command may run without `CLAUDE_PID`. In that case it updates only an existing record for the same session that belongs to one of its live ancestors.

Updates happen under a lock. If the lock is stuck for about a second, that update is dropped rather than holding up Claude Code.

## Known limits

- **Approval can linger.** No hook reports your answer. An allowed tool shows approval until it finishes; a denied one clears at the next event.
- **Done can be early.** If another `Stop` hook makes Claude continue, DshBar may show Done until the next tool finishes or the next `Stop`.
- **Errors can be missed.** Claude Code does not send `StopFailure` for every failed request, notably in `claude -p`.
- **Model can be missing.** It is read only when a session starts or compacts, and Claude Code does not always send it.
- **Turn counts are DshBar's own.** They include turns that Claude Code starts itself, for example after a background task.
- **Timings are approximate**, since they are measured when hooks run.
