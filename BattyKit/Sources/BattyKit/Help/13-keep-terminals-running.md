# Keep Terminals Running

This is on by default. New terminals run in a background helper, so quitting, crashing, updating or restarting Batty doesn't end them. When Batty opens again it brings back your Windows, Sessions, splits and Tabs, and your view Panes such as Git Status, Process Status, System Metrics and LM Studio Dashboard, and reconnects them to the terminals that kept running. An AI agent can still read a Tab it opened itself, once you have looked at that Tab. It can also still wait for the command it started there, and gets its exit code even if the command ended while Batty was closed. Commands started with `--wait` are the exception: Batty can't follow those once it has been reopened.

## The macOS notification and Login Items

The first time Batty opens with it on, macOS shows a notification that a background item was added for Batty. If macOS needs your approval, Settings shows "Allow Batty in System Settings › General › Login Items." (Batty Beta in a Beta build) with an **Open Login Items** button. Turn Batty on there. Until it is approved, new Tabs run inside Batty as usual.

## What keeps running

Your terminals keep running when:

- you quit Batty (Cmd-Q, or closing the last Window),
- Batty crashes,
- Batty installs an update,
- you choose **File → Restart**. This menu item appears only while the setting is on, and restarts without asking "Quit Batty?". If the Project Editor has unsaved changes, it still asks about those.

Sessions that were waiting for you still show it: their unread bells are back in the Bell Feed and on the badges, without a new banner. What rang while Batty was closed is in the Bell Feed too: the last notification of each Tab, or its bell, with the time it rang. From then on bells and notifications from the terminals reach you as usual, also from Tabs you haven't opened yet. If a shell ends before you open its Tab, the Tab stays until you open it, and closes then. Until you read them, the texts of unread bells are in Batty's layout file on your Mac, which only your user account can read. Pending Reminders come back with their Sessions, and so do due ones you haven't read. A Reminder that came due while Batty was closed shows as a missed Reminder. If a program ended while Batty was closed, its output stays and the Tab shows "[Process exited (code N) while Batty was closed. New shell started.]"

Batty saves your layout every couple of seconds, so after a crash the last few seconds of layout changes may be missing. A terminal opened in those seconds isn't lost: the next time Batty opens, it is back in its Pane or Session, or in a Session of its own at the end of the Sidebar.

If you close the last Window while the Project Editor has unsaved changes and then carry on in a new Window, Batty saves the new Window's layout from then on. The closed Window doesn't come back, but a terminal of it that is still running is in the Sidebar the next time Batty opens.

## If the saved layout can't be read

If Batty can't read all of its saved layout, it brings back what it can. A terminal that is still running but lost its place is shown in the Sidebar as well, and a row in the Bell Feed tells you. Batty keeps the file it couldn't read beside the new one, as `terminal-layout.unreadable-<date>.json` in `~/Library/Application Support/Batty` (the three newest are kept).

## What still ends a terminal

- Closing its Tab, Pane or Session.
- Closing a Window other than the last one.
- **Kill Helper…** in Helper details (see below).
- Removing Batty. Moving the app to another folder is fine, and so is renaming or replacing it. But if Batty is closed and its app is in the Trash or deleted, the terminals end after an hour with the Mac awake.
- Going back to an older version of Batty that can't take the terminals over. They end once Batty is closed.
- A helper that isn't from Batty's developer. Batty replaces it at the next launch.

For the last three, a row in the Bell Feed says how many terminals were ended, and why.

**Logging out and restarting your Mac:** not yet tested. Until this page says otherwise, expect your terminals to end when you log out or restart, and Batty to reopen your layout with new shells.

## Quitting

The quit question counts only the terminals that will close: "N terminals will close. The other terminals keep running." When every terminal keeps running, Batty asks only if pending Reminders would be cancelled. **Confirm quit when terminals are open** in Settings still turns the question off.

## If the helper isn't available

If Batty can't reach the helper, a new Tab shows "[The terminal helper isn't available. This tab runs inside Batty and ends when Batty quits.]" and works like any other Tab.

If the helper doesn't answer at all, a Tab first shows "[Waiting for the terminal helper…]". After about 20 seconds Batty stops waiting. The Tab then runs inside Batty, and a Tab from the last time says that its program may still be running in the helper. Batty doesn't end those programs. Once the helper answers again, they are back the next time Batty opens (**File → Restart**).

After an update, the helper may need a moment to switch to the new version, or it can't while another copy of Batty is open. Batty then waits up to a minute with the same line, and never ends the programs in it. To get out of this, quit the other copy and choose **File → Restart**. To give the programs up instead, use **Kill Helper…**, which also works when the helper doesn't answer.

If Batty loses its connection to a helper that is still running, it connects again within 20 seconds and your open terminals go on, with their recent output. Only if that fails does a Tab say "Lost the terminal helper." If something you typed or pasted got lost on the way, Batty tells you.

After an update that changes the helper's version, Helper details says "The terminal helper is from a different version of Batty. Running terminals keep running. Restart the helper to use the new version: this closes them." Your running terminals are fine. **Kill Helper…** starts the new helper and closes them.

## Turning it off

Open **Settings → Advanced → Terminals** and turn off **Keep terminals running when Batty quits**. New Tabs run inside Batty again, and Tabs opened while it is off end when Batty quits. Terminals already in the helper keep running until you close them. To stop the helper completely, close those Tabs, or open **Helper details** and click **Kill Helper…**, before you turn the setting off. **Kill Helper…** isn't shown once the setting is off.

## Helper details

While the setting is on, **Helper details** shows:

- **Registration**: whether macOS has the helper registered and allowed.
- **Connection**: whether Batty is connected to the helper, and its version.
- The terminals running in the helper, or "No terminals in the helper."

**Refresh** updates the list, **Re-register Helper** registers the helper with macOS again, and **Kill Helper…** stops it and closes every terminal running in it.
