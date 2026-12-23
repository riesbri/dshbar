# Codex sessions in DshBar

DshBar can show Codex sessions next to your other agents. Support is optional and off until you install it. Codex runs a small DshBar helper at each step of a session, and the helper writes a private status record that DshBar reads.

The helper only observes. It never approves, answers or blocks anything, and it always exits 0, even on bad input. It prints `{}` for `Stop`, `Interrupt` and `SubagentStop`, where Codex expects JSON, and nothing for other events.

## What you get

| Shown | Not available |
|---|---|
| Working, waiting for the model, tool, compacting | Separate thinking or generating states |
| Approval prompts | Questions (Codex has no hook for them) |
| Done, interrupted, error | Limit reached and blocked outcomes |
| Project folder name, model, turn time | Effort, speed and context percentage |
| Output tokens per turn | Several parallel tools at once |

## Requirements

Codex **0.177.4 or newer** for everything above.

Older versions still work with less detail. The installer adds 10 of the 12 events, warns you, and leaves out waiting, output tokens and errors. Those depend on model-request hooks, which first appeared in 0.164.0 and lacked fields DshBar needs, such as the request kind that separates normal requests from compaction.

If the installer cannot find Codex or read its version, it stops without changing any file.

## Install

Choose **Connect** next to Codex in the DshBar popover, or run:

```sh
/Applications/DshBar.app/Contents/Resources/install-codex-hooks.sh
```

The release archive contains the same script.

**Then trust the hooks. This step is required:**

1. Open `codex` and run `/hooks`. In Codex Desktop, use **Settings > Hooks**.
2. Review and trust the DshBar entries.
3. Start a new Codex session.

Codex silently skips untrusted hooks, so DshBar shows no Codex sessions until you do this. The installer cannot do it for you.

| Option | Default |
|---|---|
| `--app PATH` | The app containing the script, then `/Applications/DshBar.app`, then a local build |
| `--helper PATH` | The helper inside that app |
| `--codex PATH` | `codex` on `PATH` |
| `--hooks PATH` (or `--settings PATH`) | `${CODEX_HOME:-~/.codex}/hooks.json` |
| `--support-dir PATH` | `$DSHBAR_SUPPORT_DIR`, or `~/Library/Application Support/DshBar` |
| `--uninstall` | Remove DshBar's hooks |

### What the installer changes

- It copies the helper to `~/Library/Application Support/DshBar/CodexHooks/`. Hooks point at that copy, so moving the app does not break them.
- It adds one handler per event to `hooks.json`. Your own hooks are kept.
- It never edits `config.toml`. Codex loads hooks from both files, so declaring them twice would run each one twice.
- Before its first change it saves the original as `hooks.json.bak`. It never overwrites an existing backup, so that file can be older than your latest hooks.
- It writes the file atomically and keeps its permissions. JSON keys are written back in sorted order, so expect a reordered file.
- If the file is not valid JSON, it stops without changing anything.

## Upgrade

Replace DshBar.app and run the installer again. This updates the helper copy.

Codex ties trust to the hook declaration: event, command and timeout. Updating the helper at the same path keeps your trust. If a DshBar release changes a declaration, Codex marks that entry as modified and skips it until you trust it again in `/hooks`.

After upgrading Codex from an older version to 0.177.4 or newer, run the installer again to add the two missing events, then trust them.

## Uninstall

```sh
/Applications/DshBar.app/Contents/Resources/install-codex-hooks.sh --uninstall
```

Then restart your Codex sessions. Only DshBar's handlers are removed. If nothing else is left in `hooks.json`, the file is deleted.

The helper copy stays on disk, because another hooks file may still use it. The script prints its path so you can delete it. Codex may also keep its trust entries for the removed hooks in `config.toml`; DshBar does not touch them.

## How events map to status

"Root" means the main session rather than a subagent.

| Event | Status |
|---|---|
| `SessionStart` | Ready, with the previous turn cleared. After a compaction, stays compacting |
| `UserPromptSubmit` (root) | Working; starts a new turn |
| `PreModelRequest` (root, normal request) | Waiting |
| `PostModelRequest` completed | Status unchanged; adds output tokens |
| `PostModelRequest` failed | Error, until a retry starts |
| `PostModelRequest` cancelled | Unchanged; `Interrupt` follows |
| `PreToolUse` (root) | Tool, labelled Bash, Edit, MCP, Agent or Tool |
| `PermissionRequest` (root or subagent) | Approval |
| `PostToolUse` (root) | Working |
| `PostToolUse` (subagent) | Working, only if that approval came from a subagent |
| `PreCompact` (root) | Compacting |
| `PostCompact` (root) | Working if a turn is active, otherwise ready |
| `Stop` (root) | Done, or working if Codex says a stop hook is continuing the turn |
| `Interrupt` (root) | Interrupted |
| `SessionEnd` (root) | Session removed |

Other subagent events are ignored, and so are model requests made for compaction.

A killed or crashed session sends no final event. DshBar stops showing it as soon as its process is gone, and the leftover record is deleted the next time a Claude Code or Codex session starts.

### Output tokens

The count is the sum of output tokens over the turn's completed root requests. Failed, cancelled, compaction and subagent requests are left out.

If any completed request reports no usable token count, the whole figure is omitted, because a partial sum would be misleading. It is also omitted for turns that end in an error or are interrupted.

## Privacy

Everything stays on your Mac. The helper makes no network requests, starts no other programs and writes no logs.

**Stored:**

- a one-way hash of the session ID
- process ID and start time
- status, turn count, timings and output tokens
- the tool label from the table above
- model and the last folder name of the working directory
- short lists of hashed turn, request and tool IDs, used to ignore duplicate events

**Used, then discarded:** event name, tool name, request kind and status, and whether the event came from a subagent.

**Never stored:** prompts, replies, tool inputs and results, error text, transcript contents or paths, full folder paths, and raw IDs. The helper never opens the transcript. The only environment variable it reads is `DSHBAR_STATUS_DIR`.

## Session identity

Records live in `~/Library/Caches/dsh-status-v2/`, in a folder only you can read. Each file name combines the Codex process ID, its start time and 16 hex characters of `sha256("codex:" + session_id)`. DshBar checks the process ID and start time, so a reused process ID cannot revive an old session.

Codex does not tell hooks its process ID. The helper looks up to six levels up its process tree for the nearest program named `codex`, and does nothing if there is none. The hook command starts with `exec` so that no extra shell sits in between.

Updates happen under a lock. If the lock is stuck for about a second, that update is dropped rather than holding up Codex.

### Duplicate events

Codex can deliver an event twice, for example when hooks are also declared in a trusted project. The helper recognises repeats by their hashed IDs and ignores them. Retries have a new attempt number, so they still count.

The hashed IDs and token totals are kept in the record under keys starting with `_`. They are internal and may change; other tools should not rely on them.

## Known limits

- **Errors can flicker.** Codex reports a failed request before it is known whether a retry will succeed, so Error can appear briefly during a retry.
- **Approval can linger.** No hook reports your answer. An allowed tool shows approval until it finishes; a denied one clears at the next model request, `Stop` or `Interrupt`.
- **Questions are not shown.** A request for your input appears as an ordinary tool, if at all.
- **One tool at a time.** With parallel tools, only the latest is shown.
- **Some duplicates cannot be detected**, because not every event carries an ID, and only the most recent IDs are remembered.
- **Timings are approximate**, since they are measured when hooks run.
