# Using DshBar

## States

| State | Meaning |
|---|---|
| Ready | The session is idle and has no finished turn to show |
| Waiting | A model request is open and nothing has arrived yet |
| Thinking / Generating | Reasoning or visible text is arriving |
| Tool | The agent is running a tool |
| Compacting | The agent is shortening its context |
| Working | The turn is active but the exact phase is unknown |
| Approval / Needs input | The agent is waiting for you |

A finished turn shows its result until the next turn starts or the session ends: **Done**, **Interrupted**, **Error**, **Limit reached**, **Blocked** or **Unknown**. Opening the popover does not clear it.

Not every agent reports every state. See the notes for [Claude Code](claude-code.md) and [Codex](codex.md). With DeepSeek Harness, questions show as a running tool, and plan reviews and sign-in prompts do not appear, because Harness offers no way to observe them.

**No active session** means no connected agent has a live session. A newly opened Harness frontend shows this until your first prompt.

### Compaction

While context is being compacted, the popover shows **Compacting context…**. Afterwards it shows whether the last attempt completed, failed, was interrupted or ended with an unknown result. Compaction never counts as a finished turn.

## Which session is shown

In **Automatic** mode, DshBar picks in this order:

1. The session in the focused Herdr tab, if **Follow Herdr tab** is on (see below)
2. A session waiting for approval or input
3. A session that finished within the attention window (8 seconds by default)
4. Active work
5. Older results, then ready sessions

Choosing a session in the **Session** menu overrides all of this until you choose **Automatic** again.

### Herdr

Herdr is a terminal tool that arranges agents in workspaces, tabs and panes. With **Follow Herdr tab** on (the default) and two or more live sessions, DshBar asks the local `herdr` command once a second which pane is focused, and shows that pane's session. It never reads pane contents. If Herdr is not running or there is no clear match, the normal order applies.

## Keyboard and focus

- **⌃⌥⌘D** shows or hides the popover from any app. It does not take keyboard focus; click the popover to give it focus.
- **←** and **→** switch sessions. This counts as a manual choice.
- **Esc** closes the popover.
- **Focus**, or clicking a notification, opens the session's terminal. DshBar tries the matching Herdr pane first, then the terminal app that owns the process. It never types anything for you.

## The numbers

- **Elapsed** in the popover is the turn time, and it freezes when the turn ends. The timer in the menu bar is the time in the current phase.
- **Speed** is measured on the most recent model call that streamed for at least 250 ms: output tokens divided by streaming time. It is not a live rate.
- **Output** is the provider's token count for the turn. It is left out if any message lacks a valid count, so you never see a partial sum.
- **Context** is how much of the context window the session uses now. A dash means it is not available.

## Preferences

| Preference | Default | What it does |
|---|---|---|
| Menu label | State + timer | What the menu bar item shows |
| Show speed / output / context | On | Which numbers appear |
| Hide project name | Off | Leaves the name out of the app, notifications, widget and local CLI output, and out of new history rows. Rows already saved keep it, but are shown without it |
| Follow Herdr tab | On | See [Herdr](#herdr) |
| Attention window | 8s | How long a finished session keeps priority |
| Notify on Done / failure / approval or input | Off | macOS notifications |
| Notification sound | Off | Plays the system sound with them |
| Launch at login | Off | Registers DshBar as a login item |
| Check for updates | Off | Asks `api.github.com` for the latest release. It only tells you; it does not install |
| Record turn history | Off | See below |

Changes apply immediately, including those made with `dshbar preferences import`.

### Turn history

When on, DshBar saves one row per finished turn: end time, result, duration, output tokens, speed, model and project folder name. Rows are kept for up to 90 days and 10,000 turns in `~/Library/Application Support/DshBar/History`. **Erase history** deletes them at once. Export them with [`dshbar history`](cli.md).

## Diagnostics

The **Diagnostics** section shows where DshBar looks for sessions, how many records it accepted, and why it rejected others. **Copy diagnostics** gives you a summary to paste into a bug report. It contains no project names, session IDs or full paths.

If a session is missing:

1. Check that you restarted the agent after connecting it.
2. For Codex, check that the hooks are trusted in `/hooks`.
3. Open Diagnostics and look at the rejected counts. `dead_process` is normal after an agent exits.
