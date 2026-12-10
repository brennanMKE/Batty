# Keep Terminals Running

This is optional and stays off until you turn it on. With it on, new terminals run in a background helper, so quitting, crashing, updating or restarting Batty doesn't end them. When Batty opens again it brings back your Windows, Sessions, splits and Tabs, and your Git Status, Process Status and System Metrics Panes, and reconnects them to the terminals that kept running.

## Turning it on

Open **Settings → Advanced → Terminals** and turn on **Keep terminals running when Batty quits**.

Only Tabs you open after that run in the helper. Tabs that were already open still end when Batty quits; they come back in the same place with a new shell.

## The macOS notification and Login Items

When you turn it on, macOS shows a notification that a background item was added for Batty. If macOS needs your approval, Settings shows "Allow Batty Beta in System Settings › General › Login Items." with an **Open Login Items** button (in a Beta build the item is named Batty Beta). Turn Batty on there. Until it is approved, new Tabs run inside Batty as usual.

## What keeps running

Your terminals keep running when:

- you quit Batty (Cmd-Q, or closing the last Window),
- Batty crashes,
- Batty installs an update,
- you choose **File → Restart**. This menu item appears only while the setting is on, and restarts without asking "Quit Batty?". If the Project Editor has unsaved changes, it still asks about those.

Pending Reminders come back with their Sessions. A Reminder that came due while Batty was closed shows as a missed Reminder. If a program ended while Batty was closed, its output stays and the Tab shows "[Process exited (code N) while Batty was closed. New shell started.]"

Batty saves your layout every couple of seconds, so after a crash the last few seconds of layout changes may be missing.

## What still ends a terminal

- Closing its Tab, Pane or Session.
- Closing a Window other than the last one.
- **Kill Helper…** in Helper details (see below).

**Logging out and restarting your Mac:** not yet tested. Until this page says otherwise, expect your terminals to end when you log out or restart, and Batty to reopen your layout with new shells.

## Quitting

The quit question counts only the terminals that will close: "N terminals will close. The other terminals keep running." When every terminal keeps running, Batty asks only if pending Reminders would be cancelled. **Confirm quit when terminals are open** in Settings still turns the question off.

## If the helper isn't available

If Batty can't reach the helper, a new Tab shows "[The terminal helper isn't available. This tab runs inside Batty and ends when Batty quits.]" and works like any other Tab.

After an update that changes the helper's version, Helper details says "The terminal helper is from a different version of Batty. Running terminals keep running. Restart the helper to use the new version: this closes them." Your running terminals are fine. **Kill Helper…** starts the new helper and closes them.

## Turning it off

New Tabs run inside Batty again. Terminals already in the helper keep running until you close them. To stop the helper completely, close those Tabs, or open **Helper details** and click **Kill Helper…**, before you turn the setting off. **Kill Helper…** isn't shown once the setting is off.

## Helper details

While the setting is on, **Helper details** shows:

- **Registration**: whether macOS has the helper registered and allowed.
- **Connection**: whether Batty is connected to the helper, and its version.
- The terminals running in the helper, or "No terminals in the helper."

**Refresh** updates the list, **Re-register Helper** registers the helper with macOS again, and **Kill Helper…** stops it and closes every terminal running in it. The "Pretend protocol" switch is a testing aid; leave it off.
