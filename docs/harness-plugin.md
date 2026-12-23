# Harness plugin design

How DshBar gets status out of DeepSeek Harness, what it can and cannot observe, and the security
model. To install it, see [INSTALL.txt](../INSTALL.txt). For the record format and tests, see
[plugin/README.md](../plugin/README.md).

The plugin runs inside the Harness host and only observes, so it works the same under every
frontend. It has no runtime dependencies and supports Harness
**0.3.0-rc.4**, **0.3.0-rc.5** and **0.4.0-alpha.1**.

## Why a native helper

Node cannot open files relative to a verified directory (`openat`, `renameat`), read ACLs or read a
process's birth identity (`proc_pidinfo`). A small native helper does those parts. It is not a
daemon: it runs once per publication and exits.

Node's `process.hrtime` reads `CLOCK_MONOTONIC_RAW`, so v2 records use that clock. The helper checks
that both agree within 1 s at startup and disables publishing otherwise. The reader converts the
timestamps to `CLOCK_MONOTONIC`.

## Architecture

```
Harness host (any profile)
  plugin/src/index.js    listeners: agent/created, agent/disposed, session/disposed,
                         session/event, agent/status, agent/assistant-stream
  plugin/src/tracker.js  pure projection: root sessions → change-only record shapes
  plugin/src/writer.js   one helper run at a time; latest value per session; backoff; fail closed
        │  spawn (posix_spawn ≈ 0.4 ms on the host thread, after the listener returns)
        ▼
  dshbar-status-writer identity|write|remove|sweep <pid> [key]
        │  verifies <pid> == getppid() and reads its birth identity via proc_pidinfo
        ▼
  ~/Library/Caches/dsh-status-v2/<pid>-<sec>-<usec>-<key>.json      (real home via getpwuid_r)
        ▼
  DshBar  DirectoryMonitor([v1, v2]): records merged, never deduplicated
```

**Identity.** The filename and record carry the host's exact process birth identity. `key` is
16 random hex characters per root session, so one host can publish many records. The helper
publishes only for its own parent, so a process cannot write records under another PID.

**Root vs. delegated.** A session is a root when `header.origin` is absent or `'rewind'` (0.3
rewind children are ordinary top-level Sessions). `parentSession` alone also marks ordinary forks.
A subagent's approval requests bubble to its root through the
`header.parentSession` chain. Child activity never becomes a record.

**Replay.** Seed events never publish on `session/event` (`packages/core/session/src/index.ts` upstream), and stream
frames are live only. Resumed sessions therefore start Ready, and their history is invisible.

**One producer per host.** DshBar does not deduplicate records. Early dshrs builds (then called
dshline-rust) had their own exporter, enabled by `DSHLINE_STATUS_EXPORT=1`. Do not use it together
with the plugin; the installer warns when the variable is set.

**Listener safety.**
- Every listener is wrapped: exceptions are counted and never reach Harness.
- Every listener returns `undefined`. `agent/created` is awaited serially, and a probe whose
  listener returned `true` silenced later listeners, ours included.
- Listeners do no I/O; the helper starts from `setImmediate`.
- The per-chunk path is one `WeakMap` lookup and needs no allocation.

**Bounds.**
- 32 roots, 256 known children, 128 tools per turn, 64 pending approvals.
- At most one helper run at a time; pending work is at most one entry per session.
- Records are at most 4096 bytes; oversized or invalid records are dropped, not retried.
- Helper runs time out after 2 s.

**Failure and recovery.**
- A key is *possibly on disk* from the moment its write is issued, whatever the helper's exit status.
  The obligation to clean it up ends only when a removal succeeds or the fallback unlink reports
  `ENOENT` (absence established). A failed fallback unlink keeps the obligation and queues a removal.
- Failures back off from 100 ms to 5 s.
- After 30 s of continuous failure, every possibly published record is withdrawn (fail closed). The
  newest state of each live session is then retried every 30 s and republished when the helper works
  again, without depending on new tracker activity.
- While withdrawn, every failed attempt withdraws again, so a recovery write that reached the disk but
  reported failure does not stay visible. A record stays visible only while both the helper and the
  path-based unlink fail. It is then retried every 30 s, and it disappears from DshBar as soon as the
  host exits, because its process identity no longer matches.
- **Memory bound.** New sessions are not published while 64 cleanup obligations are pending. Their
  newest state is kept for recovery. Pending work is therefore bounded by 64 obligations plus the 32
  live roots, however long failures last and however many sessions come and go.
- **Startup retry is finite.** If the helper cannot run, for example while macOS scans a freshly built
  binary, identity resolution is attempted three times in total: at start, then after 5 s and after a
  further 10 s. If the third attempt also fails, or the helper reports a wrong identity or clock,
  publication stays disabled for that Harness host's lifetime.

**Disposal.**
- When a session is disposed, its removal is queued *behind* any in-flight write for that key, so a
  disposed session is never recreated.
- Host shutdown kills the in-flight helper, then removes every possibly published record
  synchronously. The helper takes the directory `flock`, so a rename already in progress finishes first.
- If the helper cannot run, the exact own filenames are unlinked by path (see the threat model).

## Where each field comes from

| Field or state | Source |
|---|---|
| ready / working | `agent/status`, `turn/start`/`turn/end` |
| waiting / thinking / generating / working (tool-call deltas) | `agent/assistant-stream`: start, nonempty reasoning/text deltas, tool-call deltas; attempt-ID gated |
| tool + label | `tool/call` / `tool/result`; six fixed labels |
| compacting | matched `compaction/start`/`compaction/summary`/`compaction/end` by compaction ID and turn owner (`null` = standalone manual); active phase elapsed includes approval overlap |
| compaction outcome | matched `compaction/end`: `completed` only with a prior matching summary, `failed` on error, `interrupted` on abort/cancel, `unknown` without summary or on abandonment; a missing value never means success |
| approval | `approval/asked`/`approval/decided`, including from subagents |
| question | Not published: no reliable source |
| connecting / offline / sign-in | Not published: known only to the frontend. A dead host's record is rejected by its process identity |
| project | header `cwd`, `workspace-root/change` → basename |
| model / effort | `agent.model.current()`, `request/header`, `model/selection` |
| context % | `tokenMeter.contextPressure()` (provider-measured) and never estimated |
| output tokens | Σ `assistant/message.usage.outputTokens` within the live turn; active and after a `completed` settlement only when every committed message had valid usage and none was interrupted; other outcomes omit it |
| speed | last committed, non-interrupted `assistant/message` whose stream `end` seq matches; span ≥ 250 ms; a later call without a valid rate leaves it in place; other outcomes omit it |
| turn, outcome, settlement | `turn/start.turn`, matched `turn/end.turn`/`reason.kind` (explicit mapping, unknown → `other`, idle without an end → `unknown`); `turn_ended_uptime_ms` frozen at settlement |

Not collected: input, cache and reasoning tokens, and subagent counts.

## Questions

A pending `ask_user_question` call does not prove that a human is being asked. The call is recorded
before any answerer accepts it, and without an answerer it fails with `NO_PROVIDER`. Plan reviews and
other `userQuestions.ask()` callers never appear as a tool call at all. The only reliable signal is
the `user-questions/request` answerer chain, and a plugin cannot watch that without joining it.

DshBar therefore omits the state and shows `ask_user_question` as a running tool. The smallest fix
upstream would be two events around `UserQuestionService.ask()`, proposed in
[Discussion #15876](https://github.com/deepseek-ai/deepseek-harness/discussions/15876).

## Threat model

**Trusted:**
- the user account that runs Harness and DshBar, and root;
- administrators who can already replace applications in `/Applications`.

A process running as the same user can read the user's files, ptrace their processes and edit their
Harness profile, so same-user tampering is **out of scope**. No check here claims to stop it.

**Protected against:**
1. **Other local accounts reading telemetry.** Covered by the private 0700/0600 files, ACL rejection
   and the fd-relative operations below.
2. **Misconfiguration.** For example, an inherited ACL on `~/Library/Caches`, a symlinked or
   replaced status directory, or an unexpected file type in the directory.
3. **Stale or foreign records.** PID reuse, dead hosts, and records whose name and contents disagree.
4. **The plugin executing a binary another account can replace.** See the helper trust rules below.

**Helper trust (plugin side).** The helper runs with the host's privileges. Before using it, the
plugin requires all of the following:
- an absolute path that is canonical (`realpath` equals the path, so it contains no symlinks);
- a regular executable file owned by the user or root, writable by neither group nor others;
- every directory above it owned by the user or root and not world-writable. Group-writable
  directories are accepted only when owned by root, such as `/Applications` (`root:admin 775`).

Not checked: ACLs on the helper or its directories (Node cannot read them), and replacement by the same
user between the check and an exec. Both fall under the trusted boundary above.

**Path-based fallback unlink.** Used only when the helper cannot run. It unlinks this host's exact
record names in the configured directory by path, so it is not protected against that directory being
swapped. It reads and writes no data, so the worst a swap can cause is deleting a same-named file
elsewhere, and only a trusted account can perform the swap.

**`DSHBAR_STATUS_DIR`.** This is the isolation override used by tests. It comes from the host's
environment, which is already trusted. Every directory check (owner, 0700, no ACL, `O_NOFOLLOW`)
applies to it unchanged.

## Security

| Guarantee | How |
|---|---|
| 0700 directory owned by the user, no extended ACL | Helper `mkdir 0700`, then `open(O_DIRECTORY\|O_NOFOLLOW)` plus `fstat` and an ACL check. A wrong mode is refused, never repaired. |
| Directory replacement and symlink races | Every operation is relative to the verified directory fd (`openat`/`renameat`/`unlinkat`). Tested: path swapped after verification, symlinked directory. |
| Inherited ACL | Staging file checked with `acl_get_fd_np` before data is written. Tested: an ACL added *after* directory verification (`file_inherit`) is rejected and nothing is left behind. |
| 0600 exclusive staging, atomic rename | `O_CREAT\|O_EXCL\|O_NOFOLLOW`, `fchmod 0600`, per-helper staging name, `renameat` |
| Size ≤ 4096 bytes | Enforced by plugin, helper and reader |
| Process identity and PID reuse | Exact `pbi_start_tvsec`/`usec` of the helper's parent. The reader requires a live match; the sweep removes stale records. |
| Real account home | `getpwuid_r` in the helper and the v2 reader. |
| Privacy | Basenames only, strings bounded to 120 bytes, control and bidi characters dropped. No prompts, text, reasoning, commands, arguments, results, errors or session IDs. |

New trust surface: the helper path and `DSHBAR_STATUS_DIR`, both described in the
[threat model](#threat-model).

## Cost

The plugin does no work while a session is idle: there are no timers or writes. A turn causes roughly
4 to 15 short helper runs, started after the event listener returns.

## Frontends

The integration suites pass on all three versions without an API key, using the upstream mock model server:

| Frontend | Covered by |
|---|---|
| Headless | `keyless.mjs` |
| SDK, including two sessions and a subagent | `sdk-two-roots.mjs` |
| Web, through the real UI in headless Chrome | `web.mjs` |
| ACP over stdio | `acp.mjs` |
| Desktop host (`apps/desktop-host`, not published to npm) with its Web UI | `desktop.mjs` |

The packaged Electron app has not been tested. It loads only its own `desktop` profile, which only its
bundled `dsh` may change, so the installer uses that `dsh` for it.

Differences worth knowing:

- **Web and Desktop** create a blank session before the first prompt, so a Ready record appears
  early. Closing the browser tab or archiving a session does not end it; its record goes away when the
  host exits.
- **ACP** publishes Ready on `session/new` and removes the record on `session/close`.
- **Desktop** waits for a loopback credential over IPC before it starts, as documented in upstream's
  `apps/desktop/README.md`. `desktop.mjs` supplies a fixed test value.
- Harness 0.3 records directory changes as `workspace-root/change`, and lists `rewind` sessions like
  ordinary ones. The plugin treats them as roots.

## Compatibility

The plugin accepts exactly the versions listed in `engines.dsh`, because Harness is still changing its
events between releases. It relies on the `session/event` types, the `agent/assistant-stream` frames,
`SessionHeader.origin` and `parentSession`, and the `tokenMeter` and `agents` services. Payloads are
validated by hand and malformed events are skipped. Run the integration suites before adding a
version.
