# Desktop widget

DshBar includes a small and a medium widget, **Selected Session**. It shows the state, project, tool, time and context use of the session selected in the app. To add it, right-click the desktop, choose **Edit Widgets** and search for DshBar.

> [!NOTE]
> The widget is experimental. It may not appear in the widget gallery until DshBar releases are signed with a Developer ID.

## How it works

The app writes one file, `selected-session.json`, to the app group `group.dev.dshline.dshbar` and then asks WidgetKit to reload. The widget only reads that file. It never polls, watches files or uses the network.

- The app writes only when something visible changed.
- The file is at most 4 KB and readable only by your account.
- It holds the state, fixed labels, project folder name, timestamps and context percentage. It never holds session IDs, process IDs, paths or content. **Hide project name** applies.

| Situation | Widget shows |
|---|---|
| DshBar has never run, or the file is missing or invalid | "Open DshBar to see session status." |
| No live session, or DshBar was quit | "No active session" |
| DshBar crashed or was killed | The last status, until DshBar runs again |

## Packaging

`build-app.sh` embeds the extension in `DshBar.app/Contents/PlugIns` and signs it before the app. Keep the bundle identifiers `dev.dshline.dshbar` and `dev.dshline.dshbar.widget` unchanged, so placed widgets survive an update.
