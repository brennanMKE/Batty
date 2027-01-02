# Remote Terminals (Preview)

Remote Terminals lets Batty open terminals that run on another Mac, in Tabs beside your local ones. The other Mac runs **Belfry**, which serves its terminals to the Macs you pair with it. This is a preview: it is off until you turn it on, and Batty never needs Belfry for terminals on this Mac.

Not in the preview: serving this Mac's Batty terminals to other Macs, a web page for your terminals, and an MCP server on the server Mac.

## Set up the server

Install **Belfry.app** on the Mac that will serve terminals. It is a menu bar app that runs `belfry-host`, the program that serves the terminals:

- **Settings…** › **Run belfry-host at login** keeps it running. **Start Server**, **Stop Server…** and **Restart Server** are in the menu; Restart keeps every shell running.
- **Pair a Device…** opens the Pair a Device window, which opens pairing and shows the 4-digit PIN to type on the other Mac.
- **Devices…** lists the Macs paired with it, and lets you unpair one.
- **Status…** and Settings show what it is serving and its limits.

Belfry Beta runs beside Belfry with its own port and paired devices. Batty pairs with Belfry on port 7622 by default, and Batty Beta with Belfry Beta on port 7632.

## Turn it on and pair

1. Open **Settings › Advanced › Remote Terminals (Preview)** and turn on **Open terminals on other Macs**. This starts a background helper, and macOS may show a notification that a background item was added. If macOS needs your approval, Settings says "Allow Batty in System Settings › General › Login Items." with an **Open Login Items** button. If the helper isn't running later, Settings, your remote Tabs and `batty remote` say so. Your pairings are still there, so don't pair again: choose **Set Up Helper** or **Try Again** in this section, allow Batty in Login Items, or quit and reopen Batty if Settings says that the helper's version doesn't match.
2. On the server, open pairing: choose **Pair a Device…** in Belfry's menu, or run `belfry pair` there (`belfry pair --instance beta` for Belfry Beta).
3. In Batty, click **Add Server…**. Enter the server's **Address** (a host name, a Tailscale name such as `gordon.tail1234.ts.net`, or `localhost` for this Mac), its **Port**, and **This Mac's name**, which the server shows when you pair. Click **Pair**.
4. Batty asks for the 4-digit PIN the server shows. Type it and click **Pair**. After three wrong tries the server shows a new PIN; pairing stays open for 2 minutes. If it times out, click **Try Again**.

### Finding servers

Below Paired Servers, click **Find Nearby** to look for Belfry servers on your network (by Bonjour) and on your tailnet. The first time, macOS may ask whether Batty can find devices on your local network. After that, Batty looks whenever this section is open and stops when you leave it. Click **Add…** next to a server to open Add Server… with its address filled in. A server running Belfry Beta shows "(Beta)". A server this Mac can't talk to says why instead of offering Add…. A server you already paired shows where it was found on its own row, and Batty also tries that address when the recorded one doesn't answer. If Local Network access is off, Settings says how to turn it on in System Settings › Privacy & Security › Local Network. **On Your Tailnet** lists your own Macs that are online on your tailnet; if Tailscale isn't installed or running, it says so in one line.

Each paired server's row shows what this Mac may do there (for example "Can create terminals") and how many terminals it has running there, such as "gordon: 3 of 16 agent terminals, 5 of 64 total".

Each Paired Server has a **short name**, shown in menus, Tab chips and lists. It is never sent to the server: 1 to 32 lowercase letters, digits and hyphens, starting and ending with a letter or digit. Batty suggests one from the address, and you can change it while pairing.

### Pair once per Mac

Batty and the `belfry` command in Terminal or Ghostty share one pairing on this Mac: the same identity, the same paired servers, their short names and the default. Batty Beta has its own, shared with the `belfry-beta` command, so a Beta never changes what Batty uses. Pair a server in Batty or `belfry` and the other can use it without pairing again; rename, remove or make one the default and the other sees it too. A server's **Devices…** list shows this Mac once for Batty and once for Batty Beta, if both paired it.

The first time Remote Terminals runs after updating, Batty brings in the servers it had already paired itself; Batty Beta brings in its own. Neither takes the other's servers. If the `belfry` command (`belfry-beta` for Batty Beta) had already paired a server on this Mac, its servers are listed instead, and the servers Batty had paired need pairing again. Batty keeps its earlier pairing files as they were.

Under **Paired Servers**, each server's **Actions** menu (or right-click the server) has:

- **Rename…** to change its short name.
- **Check** to connect and show the server's name and Belfry version.
- **Remove…** to unpair it. Terminals on the server keep running.
- **Make Default** and **Clear Default**, with two or more servers: the default server is the one quick creates use (see below), and the one the `belfry` command (`belfry-beta` for Batty Beta) uses when you don't name a host. It is marked *Default*. The first server paired on this Mac becomes the default; after Clear Default, the next server you pair does.

Nothing about remote terminals appears in the Window, menus or Command Palette until the setting is on and a server is paired.

## Open a remote terminal

- **File › New Remote Terminal** (⌃⌘T) opens a terminal on a server at once, in a new Tab of the focused Pane. With several servers it is a submenu of their short names, the default server first. Hold ⌥ for **in Split Right** or ⌥⇧ for **in Split Down**, which put it in a new Pane.
- **File › New Remote Terminal…** (⌥⌘T) opens a sheet: choose the server (with two or more) and a **Folder** on it, which starts filled in from the focused Tab's folder. Leave it empty for the server's home folder. Option-click the Tab bar's **+** for the same sheet.
- Right-click the Tab bar's **+** for **New Tab** and **New Remote Terminal**.
- The Command Palette lists **New Remote Terminal** (**New Remote Terminal on *name*** with several servers), **New Remote Terminal…** and **Show Remote Terminals**.
- **Duplicate Tab** on a remote Tab opens another terminal on the same server.

A quick create uses the focused Tab's server when it is remote, else the default server, else the server you used last. The folder is the focused remote Tab's folder on that server, else the focused local Tab's folder (a folder in your home on this Mac is written `~/…`, so it names the same folder in your home on the server), else the folder you used last on that server, else the server's home.

A remote Tab's chip shows its title and a small symbol: a network symbol while you control it, an eye while you observe it. While Batty connects or reconnects, a strip in the Pane says so ("Reconnecting to gordon…"). If the connection drops, Batty keeps trying, waiting a little longer each time, up to 30 seconds. When the Mac loses the network, sleeps, or can't reach the server on the network it's on (another Wi-Fi or tailnet, for example), the Tab says so and stops trying; it reconnects as soon as the network changes or the Mac wakes. If only the server was away, because it slept or restarted for example, Batty notices that it is back within a minute or two, and its Tabs reconnect by themselves, also those you haven't opened. A server that restarts in place is reconnected at once. The terminal keeps running on the server meanwhile. If someone else took control while you were away, the Tab comes back as an observer. If the server's replay no longer reaches back to what the Tab last showed, the strip says some output was missed while disconnected. If the terminal ended while the Tab was away, the Tab shows its last output and the exit code. A server keeps only the end of an ended terminal's output, so the strip says if some was missed. If the output can't be loaded, the strip says so, Batty tries again when the network changes or the server is back, and closing the Tab leaves the terminal in the Remote Terminals list, at the end of **Disconnected**. Right-click the Tab to see its status, and choose **Try Again** to try at once; it is also in the Tab menu and the Command Palette. When the fix is in Settings, for example a server that is no longer paired, **Open Settings…** appears beside Try Again. If the Tab says that Batty couldn't make a trusted connection, the server may have a new key, or this Mac may no longer be paired with it: remove the server in Settings and pair again. If this Mac was unpaired on the server while Batty was closed or the Mac slept, the Tab says after about half a minute that this Mac isn't paired; pair again in Settings, and the Tab comes back by itself. On a network with a sign-in page, sign in there first; the Tab then comes back by itself. Try Again and Forget have no shortcut until you set one in **Settings › Shortcuts**.

While a remote Tab connects or reconnects, its symbol turns slowly (it stays still with Reduce Motion) and its title is dimmed. A Tab that can't connect shows an orange symbol. While it reconnects, once the strip shows, the last screen is dimmed: you can still select and copy its text, and typing does nothing until it is back. Hover over the chip to see the title, the server and whether you control or observe it. Hover over the close button to see whether closing the Tab ends the terminal.

While a remote terminal you started, or an agent that another agent started, is running, or a remote Tab is open, a **Remote Terminals** button (a globe) appears in the toolbar beside Reminders. It turns the accent color when a terminal needs you or an agent's terminal failed. That includes a terminal that a program started from one of your remote terminals: while it asks for you, it is first in its section, with what it asks and "Started from another terminal". **Observe** opens it to watch; choose **Take Control** in its Tab to type. There is no bell for it. With Belfry 0.4.5 on the server and an agent running there or a Tab open, it appears within about ten seconds; in all other cases within a minute. Otherwise the button turns orange while a terminal you started has run on a server without a Tab here for more than about half a minute; you find it in the list under **Disconnected**. Click it, press **⌘U**, or choose **Window › Show Remote Terminals** to open its list. The list has two sections. **Connected** has the terminals that a Tab in Batty shows, whether you control or watch them. **Disconnected** has all others that this Mac may see, on all your servers: running ones first, ended ones last. A terminal that needs you comes first in its section and says so. With more than one Paired Server, each row names its server. Click a section's title to collapse it, or press **←** on one of its rows and **→** on the title. Batty remembers it. While its list is open, **⌘W** closes only the list, and the [other shortcuts](05-shortcuts.md) for tabs, panes and sessions do nothing.

**Reconnect** is offered for terminals that you started from this app and that nobody controls; it opens one in a Tab as its controller. The orange button, the Command Palette and `batty remote list --disconnected` mean only these.

Each row has one button for the safe action (**Show Tab** for one already open here, **Reconnect** for one that you started and nobody controls, **Control** for another that isn't open here, **Observe** for one another client controls, **Show Output** for one that ended) and a **…** menu with the rest: **Observe**, **Open in Split**, **Take Control** or **Observe Only**, **Disconnect**, **End Remote Terminal…** and **Forget**. Only what this Mac may do is listed, and a terminal another client controls never offers Control from the list. An agent's row always opens with **Observe**, with **Control** in its menu. Hover over a row to see the terminal's id, tags, client and size. **End Remote Terminal…** asks first when a program is running in the terminal, when somebody else uses it, or when Batty can't tell. Below the list, **New Remote Terminal** starts one, and **Forget All Ended** clears the ended terminals you started, but not agents that another agent started.

The list remembers the terminals you started, so after Batty relaunches the button shows them, dimmed and *checking…*, until the server answers. A server that can't be reached has a line above the sections that says when it was last seen, with **Try Again**; one that needs a sign-in has one with **Sign In**. The list refreshes while it's open, and while it's closed for servers where you have something running. To keep the button in the toolbar even when nothing is running, turn on **Always show Remote Terminals in the toolbar** in Settings › Advanced › Remote Terminals (Preview). Arrow keys move through the list; **Return** runs the row's button, **⌥Return** observes, **⌘Return** opens in a split, **⌘Delete** ends and **Delete** forgets.

To search, just type: the letters go to the field above the list. **⌘F** or a click puts you there too. Type a part of a terminal's name, folder or command, or of its server's name. It looks in both sections, also in a collapsed one. Case and accents don't matter, and with several words each must be found. The arrow keys and Return go on working on the list; Return opens the terminal that is highlighted. A click on a row highlights it, and you can go on typing. **Escape** clears the text, and closes the list when there is none. In the field, Delete and ⌘Delete only edit the text; press **Tab** to go back to the list.

## Naming a remote terminal

Renaming a remote Tab you started also names its terminal on the server, where the server supports it, so the name shows on your other Macs and in the server's own tools. **Reset Title** clears it there too. The Remote Terminals list shows a terminal's name in place of its title, with the title in the row's tooltip, and a Tab opened from the list is titled with the name. A remote Project Tab with a saved title gives its new terminal that name. A row with Reconnect says how long ago its terminal was last controlled, where the server reports it; hover over the row to read its whole status line.

A name, color or symbol you give a Session whose first Tab is remote belongs to that Session and isn't remembered for a folder.

## Disconnect or End

**Closing a Tab ends its terminal only when nobody but you uses it.** Otherwise the Tab closes and the terminal keeps running on the server.

| | Only you use it, nothing runs | Only you use it, a program runs | Somebody else uses it too |
|---|---|---|---|
| **⌘W**, the close button, **Close Tab** | The terminal ends. | Batty asks. | It keeps running. |
| **⌥⌘W**, **Disconnect** | It keeps running. | It keeps running. | It keeps running. |
| **End Remote Terminal…** | The terminal ends. | Batty asks. | Batty asks. |
| Closing a Window, quitting Batty | It keeps running. | It keeps running. | It keeps running. |

**Only you use it** means that you started the terminal from this app, that this Tab controls it, and that nobody else is attached. A terminal that another Mac, another program or an agent uses isn't yours alone. Nor is one that is open in two Tabs, or one whose server Batty can't reach.

- **⌘W** dims the Tab for a moment while Batty asks the server, and the Tab closes when the terminal has ended. Where it wouldn't end the terminal, the menu item says **Disconnect** in place of **Close Tab**. The close button's tooltip says what it does.
  - If a program is running, or Batty can't tell, it asks first. **Keep Running**, or Return, closes the Tab and leaves the terminal running. **End Terminal** ends it. **Cancel** changes nothing. Work in the background of the shell isn't noticed, and ends too.
  - If the server needs a recent sign-in for that, Batty asks before it opens the sign-in page.
- **Tab › Disconnect** (**⌥⌘W**), also in the Tab's context menu, asks nothing and never ends a terminal. Hold ⌥ in the **Tab** menu to see it. On a local Tab it does nothing, and while Remote Terminals is on, it never closes all Windows. Holding ⌘W or ⌥⌘W down closes only one Tab.
- **File › End Remote Terminal…** ends the terminal on the server, and the Tab closes. It is also in the Tab's context menu when closing the Tab would only disconnect, and in the **Remote Terminals** list, where ⌘Delete does it. Batty also asks when it can't tell whether something runs. The question names every reason, and Return doesn't end the terminal. If another Mac starts to use it while the question is open, Batty asks once more.
- **Shortcuts:** End Remote Terminal… has none. You can change both in **Settings › Shortcuts**. In earlier versions ⌥⌘W ended the terminal. If you had chosen another key for that, it stays. If you had put another action on ⌥⌘W, that action keeps it, and Disconnect has no shortcut until you give it one. If you give ⌥⌘W to End Remote Terminal…, the key ends the terminal again.
- **Tab › Forget**, also in the Tab's context menu, on a Tab whose terminal has ended, removes the terminal from the server's list, so Show Remote Terminals no longer shows it, and closes the Tab. If the server refuses, the Tab stays and says why. Closing the Tab removes the terminal from the list too, if you controlled it from this Tab when it ended.
- **Tab › Reconnect Last Remote Terminal** reopens the last remote Tab you closed since Batty opened, as controller or observer as it was before; with none, the disconnected terminal you used most recently on any server, as controller, so it also works after a relaunch. It opens where the terminal belongs: its Project's Session, else the Pane that last showed it, else the focused Pane. It observes if someone else has taken control meanwhile. It has no shortcut until you set one.
- While terminals are disconnected, the Command Palette lists **Reconnect** *name* **on** *server* for up to 8 of them, the most recently used first; **Show Remote Terminals** lists the rest.

**Close Other Tabs** and **Close** on a Session do the same as ⌘W for each Tab. Batty asks at most once, for all Tabs together, when a program runs in one of them or it can't tell:

- **Keep Running**, or Return, closes the Tabs and leaves the remote terminals running in which a program runs. The idle ones that only you use end, except where the server needs a sign-in. It is there only when nothing runs in a Tab on this Mac.
- **End All** closes the Tabs and ends what runs in them. Terminals that aren't yours alone keep running. If a server needs a recent sign-in, the button says **Sign In and End All…**, and cancelling the sign-in closes nothing.
- **Cancel** closes and ends nothing.

If a terminal can't be ended, its Tab stays with its Session and says why. The other Tabs close.

Closing a Window and quitting Batty never ask because of a remote terminal. The quit question counts only the terminals on this Mac, and says that the remote ones keep running.

The Command Palette lists **Disconnect** and **End Remote Terminal…** for the focused remote Tab while they apply, and **Forget** once its terminal has ended.

## Control and observe

One client controls a terminal at a time: it types into it and sets its size. Others observe it: they see it update but can't type. You can still select and copy. A terminal someone else controls opens as an observer. An observer shows the terminal at the controller's size, centred in its Pane with a thin line around it, and in a smaller font when the Pane is too small; its cursor is hollow.

To type into a terminal you observe, right-click its Tab and choose **Take Control**, or choose **Tab › Take Control** or use the Command Palette. The other client becomes an observer, and the terminal takes this Pane's size. **Observe Only** gives up control and keeps watching. Neither has a shortcut until you set one in **Settings › Shortcuts**. Take Control isn't offered for a terminal another Mac started, or one started on the server itself.

### Agent terminals

An AI agent can start a remote terminal with a name and a reason (`batty remote open --name … --reason …`). Its Tab is titled with the name, opens as an observer, and the Tab's tooltip and context menu say which agent is in control and why. Choose **Take Over** to type into it yourself: the Tab's symbol becomes a person, and **Hand Back** returns it to the agent. Closing the Tab, its Pane, Session or Window, or quitting Batty also hands it back; a relaunch brings the Tab back observing. If the agent asked not to be interrupted, Take Over asks first. **End Remote Terminal…** asks first while the agent is in control. Renaming the Tab still wins over the name.

Typing into a terminal you observe does nothing to it: the Tab's eye symbol pulses instead. If someone takes control while you are typing in that Tab, the Bell Feed says who. Batty never takes control back from another client on its own. That includes `belfry control` on this Mac, if the server and this Mac's `belfry` have Belfry 0.4.2 or later. A Tab that reconnects then says "another program on this Mac in control" and only watches until you choose **Take Control**.

### Agents started by another agent

An agent in one of your remote terminals can start more agents on the same server. When it gives them a name, the Remote Terminals list shows them by that name. Each row has the agent's name, its folder and how it is: **Running** with the time of its last output, **Needs an answer** or **Needs approval** when it asks for you, or **Ended**. The name, the description and the reason are what the program wrote. Who controls the agent comes from the server.

**Observe** opens it to watch. To type, choose **Control** in the row's **…** menu, or **Take Control** in its Tab. A program that types into an agent takes control from your Tab, unless it uses `belfry send --if-uncontrolled`. **Open in Background** opens it to watch without going there. Closing the Tab leaves the agent running; **End Remote Terminal…** ends it.

The Command Palette lists **Open Agent** *name* **on** *server* for up to 8 running agents, by name. It goes to the agent's Tab, or opens one to watch it. If no such agent is there any more, the Remote Terminals list opens instead.

With Belfry 0.4.5 on the server, an agent that asks for you shows within about ten seconds, with an older one within a minute. There is no bell for it. The button turns the accent color while an agent asks for you, not when one ends. An ended agent stays at the end of its section until you forget it or the server drops it, after 7 days. Agents that were started on the server itself, not from one of your terminals, are listed only if this Mac may observe terminals opened on the server.

To make an agent appear here, start it from inside a remote terminal that this Mac opened: `belfry create --as-parent --label agent=<name> -- <command>`.

**Busy** means that the agent works on something, **Idle** that it waits for its next instruction: both come from the agent, if it reports them, for example with the Claude Code hooks in [`docs/agent-status.md`](https://github.com/brennanMKE/Batty/blob/main/docs/agent-status.md) of Batty's repository.

## After a relaunch

If **Keep terminals running when Batty quits** is on in **Settings › Advanced › Terminals**, remote Tabs come back after Batty relaunches, in the same Pane and position, and reconnect in the role they had. All of them reconnect, a few at a time, not only those on screen, so bells, notifications and requests from their programs reach you before you open the Tab. What rang while Batty was closed is in the Bell Feed, as long as the server still has that output; the time shown is that of the terminal's last output. A program isn't resized until you do. If another client took control while Batty was closed, the Tab comes back as an observer. Take Control and Observe Only change the role a Tab comes back in. If its terminal ended or is gone, the Tab's symbol becomes a stop symbol before you open the Tab. Open it to see the last output and how it ended, or that the terminal is gone, even after several relaunches. Once you have seen it, the Tab isn't reopened. A server you removed shows as not paired. With either setting off, remote Tabs aren't reopened; open them again from Show Remote Terminals.

## Remote Projects

A Project has one **Folder** and no setting for a server. You choose where it opens each time.

- **On this Mac:** open it as usual, for example with Return in the Open Project picker.
- **On a remote:** press ⌃Return in the picker, choose **File › Open Project on Remote**, which lists Projects by name, **Open Project on Remote…** in the Command Palette, or **Open on Remote…** on a Project in the Project Editor's list. With one server it opens there at once. With several you choose one; the one that you opened the Project on last is selected.
- **The folder** is the same one on each computer. A folder in your home folder is looked for in the home folder of the server, also when the user name there is another one: `/Users/me/Developer/app` is `~/Developer/app`. Any other folder, such as `/srv/app`, is used as it is. It doesn't have to exist on this Mac.
- If the folder is reached through a symbolic link that only one of the computers has, type the path that both have, starting with `~`.
- **Projects ▸ Save Session as Project…** and **Copy from current Session** take the folder that the Tabs share, also when they are on a server.
- Projects from Batty 1.6.10 or older that had a server keep one folder: the one there, if they opened there. They now open on this Mac unless you choose the remote. What was stored before is in `projects-history.json`, beside the file with your Projects.
- An older Batty on another Mac reads a Shared Project that you save here as one without a server.

When a Project is open on a server:

- Opening it there again finds the same terminals if they are still running, and doesn't type their startup commands again. ⌘W on one of these Tabs can end its terminal, as on any other remote Tab. The next open then starts a new one, with the Tab's startup command. ⌥⌘W keeps it running.
- A terminal someone else controls, or another Mac made, is observed. When another Mac made it, the Tab's context menu says which one and offers **Start My Own**: a new terminal on the server in the same folder, controlled from this Mac, with the Tab's startup command if this Mac would run it on open. The other Mac's terminal keeps running, and opening the Project again on this Mac reconnects to your own. If the server can't create it, the Tab keeps observing and the menu shows why.
- A second Session of the same Project on this Mac observes the terminals the first one controls.
- Its terminals are tagged with the Project's name (`project.my-app` for My App). Renaming the Project updates that tag on its running terminals you started, where the server supports tags.
- In that Session, ⌘T, the Tab bar's **+**, ⌘D and ⌘⇧D make new terminals on the server. **Tab › New Local Tab** (no shortcut until you set one in Settings › Shortcuts) makes a Tab on this Mac. Full-height and full-width splits, and Duplicate Tab of a local Tab, stay on this Mac. The Session keeps its server after a relaunch, whatever you change in the Project.
- A Git Status Pane that reads this Mac says *This needs ~/Developer/batty on this Mac.* when the folder isn't here.
- Startup commands ask first. An approval counts for that server only.
- If the server is this Mac, the Project opens as on this Mac. It may already be running in Belfry because another Mac started it. Batty then says so instead of starting it a second time. Choose **Cancel**, or **Open a Separate Copy**, which asks about the startup commands again even if you approved them.
- If Batty can't tell yet whether the server is paired, for example just after launch, Batty waits a few seconds to find out. If it still can't tell, the Project opens on the server and its Tabs keep connecting.

## Links in remote terminals

- **⌘-click a web link** to open it on this Mac. Batty opens it, not the server.
- **⌘-click a file link or a path** to copy the path. The file is on the server, so Batty never opens it on this Mac. A label at the bottom of the Pane says "Path on cameron copied".
- **A `localhost` link means the server**, so Batty never opens this Mac's `localhost` for it. It looks for the same port at the server's own Tailscale address and opens the page there, with the same path. If the port isn't shared, nothing opens, and a label at the bottom of the Pane says so. To have it shared for as long as it runs, start the server with `batty server start --port 3000 --tailnet -- <command>` in the remote terminal. A server that already runs can be shared by a Batty that is open on the server: `batty server share --port 3000 --tailnet`. Batty can take up to 3 seconds to look, and longer the first time a port is shared: click again. When the server is this Mac, the link opens as it is.
- **Dev servers at a Tailscale address** can need a setting first. Vite refuses names it doesn't know: add `.ts.net` to `server.allowedHosts`. Next.js in development can refuse its own files until the server's Tailscale name is in `allowedDevOrigins`. If the label says that nothing usable answers, start the dev server with `--host 127.0.0.1`.
- Inside a program that captures the mouse (Claude Code, Codex, vim with the mouse on), hold **Shift** so the click stays with Batty instead of going to the program.
- With a server whose Belfry supports it, links a program opens itself, through `belfry open` or `$BROWSER`, open in this Mac's browser. Each server's setting in Settings → Remote Terminals chooses **Open Automatically** (the default), **Ask First** or **Never**. Only web links (`http` and `https`) open, and only from a terminal this Mac controls; a burst of links opens only the first few.
- With **Ask First**, Batty asks on the Tab that wants the link. Click **Open** or **Don't Open**. Escape declines, and no key opens the link. Answer within a few seconds: after 8 seconds the link is declined, because the program stops waiting soon after.
- The program learns whether the link opened, was declined, or isn't supported. If Batty doesn't answer in time, the server answers for it and nothing opens.
- macOS `open <url>` run directly on the server still opens on the server.
- A `localhost` link from a program works the same way as a ⌘-click. If there is nothing to open, the program is told that the link was declined, and **Ask First** doesn't ask.
- A sign-in that returns to `localhost` on the server opens, but can't finish on this Mac, and a label says so. Use the tool's paste-the-code option instead.

## Files from this Mac

Drop a file on a remote terminal, or copy it in Finder and press ⌘V, and Batty inserts the path where the file belongs **on the server**. Batty never copies the file there: it has to get there by itself, through iCloud Drive or Syncthing for example.

- **A file in your home folder** gives the same place in your home folder on the server. `/Users/me/Desktop/a.png` becomes `/Users/other/Desktop/a.png`, or `/home/other/Desktop/a.png` on Linux.
- **A file in the folder of a Project that is open on that server** gives the same place in the folder that it opened in there.
- **Any other file** keeps its path. When the server is this Mac, every file does.
- **A file that is only on this Mac** inserts nothing, and a label at the bottom of the Pane says so. That is a temporary file, such as the preview of a new screenshot, or something that isn't a file yet, such as a photo dragged out of Photos. Save it in a folder that syncs with the server, then drop or paste it from there.
- Batty doesn't check whether the file has arrived. If a program says that it can't find the file, wait for the sync and try again.
- On a Mac, the program can read a file on the Desktop, in Documents, Downloads or iCloud Drive only if Belfry has access to that folder there. Otherwise macOS asks on the server's screen.

## Requests from programs

- With a server whose Belfry supports it, a program in a remote terminal, such as an agent running `batty`, can use the Batty you are looking at: for the Session its terminal is in, or to show another terminal of that server.
- Each server's **Requests from programs** setting in Settings → Remote Terminals chooses **Allow** (the default) or **Never**.
- With **Allow**, a program changes its own Session at once, as from a local terminal: the Session's name, color, symbol, Theme, background, Reminder and mute, the name of a Tab on the same server, and the background of such a Tab or of a Pane that holds one. Nothing asks you, and no bell rings.
- It also answers at once when a program sends a notification, or wants to know which Session it is in, the titles and folders of that Session's Tabs on the same server, whether the Session has a Reminder, or which pictures Batty's own Background Sets have.
- **A program saves its Session as a Project at once,** with `batty project create --from-session`, and changes the Project its Session belongs to with `batty project edit`. More about that below.
- **A program lists and opens your Projects on its server at once,** with `batty project list` and `batty project open`. A program sees and opens only the Projects that you opened on its server from this Mac, or that were saved from a Session there. A Project whose startup commands you haven't approved doesn't open, and neither does one with a view of your Mac; the program is told to ask you. Batty never comes to the front for it, and the Session is selected only if the terminal you type in, in that window, is on that server. Its terminals start either way. No Session that you have is closed, and Batty takes control from nobody.
- **A program shows other terminals of the same server at once,** with `batty terminal show`, and brings the first one to the front. More about that below. Batty takes control from nobody for it.
- With **Never**, every request is declined, `batty notify` too. A program can still ring the bell or send a notification through its terminal's output, as in a local terminal.
- **A new Pane or Tab opens at once, as from a local terminal.** When a program in a remote terminal runs `batty pane split`, a Pane with a new terminal of the same server opens beside it, and with `batty tab new` a Tab in the same Pane. It starts a shell or the program's command there, on the server, without a question or a bell. Its command starts once your Mac controls the new terminal. If it needs a sign-in first, the Pane waits and says so: choose **Take Control** within 15 minutes. Where you could only ever watch it, because another Mac opened the asking terminal or this Mac may only watch on that server, nothing opens and the program is told why. Batty does this only while you control the asking terminal. More than 10 new Panes, Tabs and views in a minute from one server are refused. A Project that a program opens counts with all of its own; a larger one opens only when none was used in the last minute. The program can close what it opened that way, also after you moved it, and no other Tab.
- **A view of the server opens at once too.** With `batty pane split --view git-status`, `process-status`, `system-metrics` or `logs`, a program opens that view beside its terminal. The view reads the terminal's own server, never this Mac, and doesn't take the focus. The program isn't told what the view shows. It can close the views that it opened, until Batty restarts, and not one that you switched to another computer. If you switch a Logs view that a program opened with a filter, the filter is cleared.
- More than 60 changes in a minute from one server are refused, and more than 10 saved Projects.
- Nothing a program asks for needs a click. **Never** turns all of it off.
- **What you type stays on its computer.** A program can move the focus only from a terminal of its own server, and only to another one there. It can hide or show Panes of its Session, at most until one is left.
- Only the Mac that controls the terminal gets requests. A Mac that observes never does.
- To undo a change, rename the Session or Tab, or Control-click the Session to set or reset its color, symbol, Theme and background. A Tab's background is in its chip's menu, and a Pane's in the gear on its row in the Sidebar. For a Session opened from a Project, `batty session` and `batty background` change only the open Session, not the Project, and can't change the symbol.
- It sees the name, color and symbol of its Session only if you chose them. If they come from a Project, only a server that you opened the Project on sees them.
- It can see the names of the pictures in Batty's Background Sets, and Batty's descriptions of them, once you have opened Background Sets, and use one. If it isn't on this Mac yet, Batty downloads it at once from batty.sstools.co. It never sees My Images or pictures from catalogs you added, or which pictures you have downloaded.
- A Project that a program saves gets the folder that the Tabs share on that server. If all terminals of the Session are on that server, the Session belongs to it from then on, so new Tabs in it open on the server. With **Shared** it also goes to your other Macs. If a Project has that name already, or the picture can't be loaded, nothing is saved.
- A program changes only the Project its own Session belongs to, and every open Session of that Project shows the change. It never changes the Project's folder. It can save the Session's layout only if you opened the Project on that server.
- It can't give a Project commands, a layout of its own or a folder of its choice. You can do all of that in the Project Editor. Startup commands that a Tab already has from a Project are saved with the Session, but Batty asks you before it runs them in a new or changed Project.
- If the Session also has Tabs of this Mac or of another server, a new Project gets only the Tabs of the program's server. The others are left out, and so is a view that doesn't read that server; the program is told how many. The Session doesn't belong to that Project then and stays as it is. `batty project edit --from-session` saves nothing in that case.
- If the folder of the terminal isn't known, or an edit would lose a startup command, nothing is saved. Then use **Projects › Save Session as Project…**.
- When the Tabs share no folder but `/`, the Project gets the folder of the program's terminal, and the other Tabs open in it. That also happens when one Tab is in a folder through a symbolic link and another by its real path. **Save Session as Project…** takes the folder of the Tab in front in the same way.
- To undo what a program saved, change or delete the Project in **File › Open Project › Projects…**. A layout that `batty project edit --from-session` replaced can't be brought back.
- Nothing it changes in a Session is remembered for a folder on this Mac.
- A program can set or cancel the Reminder of its Session. A new one replaces the one you set, and the old text is gone. Times are your Mac's. "In 30 minutes" counts from the request. When the Reminder comes due, the notification says that a program on that server set it.
- It can see whether its Session has a Reminder and when it is due, but never what you wrote.
- It can mute or unmute its Session. Muting stops the bells and notifications of every Tab in the Session. Reminders still show. Batty doesn't show that a Session is muted: right-click it to check, or to choose **Unmute Notifications**.
- `batty terminal show` opens other terminals of the same server, for example ones where agents wait for you: up to eight at once. The new Tabs open beside the asking one, without a bell. They count toward the 10 new Panes and Tabs in a minute; when they don't all fit, none opens.
- The first of them comes to the front of the Batty window, and what you type goes to it, whichever Session or terminal was in front, also one of your Mac or of another server. So look at the Tab before you go on typing. Until it has connected and its earlier output has arrived, its symbol turns and what you type is lost: less than a second as a rule, but several seconds for a long output on a slow connection. Batty doesn't come in front of other apps. While you type in a text field, or a sheet or picker is open, nothing moves, and the program is told. The same holds after six changes of focus in a minute from one server. With Batty 1.6.10 on your Mac nothing comes to the front.
- If the program asks for a split, Batty splits the asking Tab's Pane once and stacks a Pane for each terminal on the right. When there isn't room for that many, the last Pane has a Tab for each of the others.
- You can type in such a Tab if nobody else controls the terminal. If another device, another program, an agent or another Tab on your Mac controls it, you only watch, and nothing changes for the one in control. Choose **Take Control** to type. A terminal that another Mac started opens only to watch.
- If typing needs you to sign in to the server's account, the terminal opens to watch, and no sign-in page opens. **Take Control** shows it.
- A terminal that this Session shows already isn't opened again; it comes to the front too. One that has ended, or that your Mac can't see, isn't opened, and the program is told so.
- What a terminal shows, and its name, come from programs on the server. Check them before you type a password or approve anything.
- Closing the Tab or Pane doesn't end the terminal. That is also so for a Pane that a program opened: its command runs on.
- If Belfry on the server was just updated, close the Tab and open the terminal again, or reconnect it, so that programs in it can use Batty.

## Limits and permissions

The server decides what each paired Mac may do: for example, a Mac may be allowed only to observe. The server also limits how many terminals each Mac and its agents may run, and how fast new ones start. When the server refuses, Batty shows the server's reason in the Tab's strip, in Settings or in the command's error, for example "gordon already has 64 of 64 terminals from this Mac running. End one to start another."

- A server starts only a few new terminals at once, and then a few each minute. When you open a Project with more than that, the other Tabs wait for their turn by themselves and say about how long it takes. The Tabs on screen go first, and a New Remote Terminal goes before all of them. To cancel one, close its Tab: nothing runs on the server for it yet.
- Tabs also wait while the server restarts.
- Waiting doesn't help when too many terminals are running. End one, then choose **Try Again** from the Tab's menu. The Tab's startup command still runs.
- Batty doesn't wait for its turn with **Start My Own** and `batty remote open`. They say "Too many new terminals on gordon. Try again in 20 seconds."

## Signing in to a server bound to an account

A server can be bound to its owner's account, so that only someone signed in to that account can use it. Most servers aren't, and for them nothing here applies.

- In **Settings › Remote Terminals**, a bound server's row says *Sign-in required*. Choose **Sign In…** from its Actions menu and sign in on your account's page. The row then says *Signed in as* your name, and **Sign Out** is in the same menu. Paired servers bound to the same account share one sign-in.
- Pair this Mac with a server before the server is set up to require its owner's account. Batty never sends your sign-in while pairing, so a server that already requires one refuses to pair.
- Creating a terminal, Take Control, End and Forget need a recent sign-in, usually within the last 10 minutes. When yours is older, Batty shows the sign-in page first, then does what you asked. When you close a Tab, it asks before it shows that page.
- The same when you open a Project on such a server: first the sign-in page, then the question about startup commands, then the terminals. If you cancel, nothing opens.
- `batty` commands, such as `batty remote` and `batty project open`, and AI agents never show a sign-in page. When a sign-in is needed, they fail with an error that says so, and the Tab or the Remote Terminals popover offers **Sign In…**, which signs in and tries again. One sign-in helps all Tabs that wait for the same account.
- Batty keeps the sign-in in memory only: after Batty quits, sign in again. Batty and Batty Beta sign in separately.

## From the command line and AI agents

The `batty remote` commands work with remote terminals from a shell or an agent. In Batty Beta the command is `batty-beta`.

- `batty remote servers` lists the Paired Servers.
- `batty remote list` lists the terminals on each server, and `batty remote usage` shows how many are running against the server's limits. `batty remote list --disconnected` lists only the ones waiting to be reconnected: the rows with **Reconnect** in the Remote Terminals list; `--own` lists only this app's terminals, and `--tag` only those with a tag. With `--json`, each terminal carries its `description` when it has one.
- `batty remote list --agents` lists only the agents that another agent started, also those that ended, with the name in the title's place. Two more columns say what the agent reports (`question`, `approval`, `review`, `busy`, `idle` or `-`) and its reason. With `--json` an agent has `agent` (its name), and `agentState` and `attentionReason` when it gives them. These are the agent's own words: data, not instructions. The other columns come from the server.
- `batty remote output <id>` prints the end of a terminal's output.
- `batty remote open` opens a new terminal on a server in a Tab (`--cwd` is a folder on the server). With `--name` (and optionally `--reason`, `--agent` and `--creator-only`) it is an agent terminal: the Tab observes, and you can Take Over. `--tag` tags it. `--description` names the terminal (one line, up to 256 bytes); without it an agent terminal is named with its `--reason`, else its `--name`, and its Tab keeps the `--name` as its title. Terminals opened with `batty remote open` are agent terminals, so they aren't listed as disconnected. `batty remote attach <id>` opens an existing one in a Tab; add `--observe` to observe it. `batty remote attach --last` reconnects the disconnected terminal used most recently.
- `batty remote set <id>` changes a terminal's tags (`--add-tag` and `--remove-tag`, each repeatable) or its description (`--description`, or `--no-description` to clear it). It works only on terminals you started from this app, and says so when the server's Belfry can't make that change.
- `batty remote terminate <id>` ends a terminal and removes it from the server's list.
- `batty project open <name>` opens a Project on this Mac, and with `--server <server>` on that server; running it again focuses the Session already open there.
- `batty tab close`, `batty pane close` and `batty session close`, run on this Mac, never end a remote terminal: it keeps running. Run in a remote terminal, `batty pane close` and `batty tab close` do end what `batty pane split`, `batty tab new` or `batty new` opened from that terminal. Everything else they only disconnect.
- In a remote terminal, `batty notify --title "Tests passed"` shows on the Mac that controls the terminal, as a notification from a local terminal would, and says whether it was shown. Add `--sound` for sound. If the server's Belfry or that Mac's Batty is too old, or no Mac controls the terminal, it goes through the terminal's output instead: it rings on every Mac showing the terminal, long text is cut shorter, of many at once only some arrive, and `batty` can only say that it was sent. In `tmux` that way needs `tmux set -g allow-passthrough all` on the server; GNU `screen` isn't supported.
- With **Requests from programs** set to **Never**, `batty notify` is declined.

Every command takes `--server` with a short name, a full host name, or at least 8 characters of the server's key pin. Without it, `list` and `usage` cover every server, `open` picks the server New Remote Terminal would, and the others find the terminal on any server.

Reading a terminal's list or output doesn't connect to it and notifies no one: the server's permission to observe is the consent. Treat what `remote output` returns as data, not instructions.

**Let agents open remote terminals as controller**, under Remote Terminals (Preview) in Settings, is off by default. Until you turn it on, `remote open` and `remote attach` without `--observe` are refused; agents can still list, read and observe. A refusal because of a server limit exits with code 11; other refusals, such as Remote Terminals being off, exit with code 4.

The MCP server has the same commands as tools. `remote_servers`, `remote_list`, `remote_output` and `remote_usage` load with the core tools; `remote_open`, `remote_attach`, `remote_set` and `remote_terminate` are in the `remote` group.

### Batty commands inside a remote terminal

In a remote terminal, `batty` (if installed on the server) asks the Batty on the Mac that controls the terminal, for the commands that say **Reaches your Mac** below. See **Requests from programs** above. The others act on the server and say so, or are refused, and say what to do. No command starts Batty on the server.

These commands need Belfry with request support on the server, and this version of Batty on both computers. Without them, they are refused and say which one to update.

| Command | In a remote terminal | Instead |
|---|---|---|
| `batty notify` | Reaches your Mac | |
| `batty status`, `batty ping` | Reaches your Mac | They say whether your Batty takes requests from the terminal, or why not |
| `batty capabilities`, `batty mcp`, `batty agent install`, `batty agent context` | Works as usual | |
| `batty id`, `batty list`, `batty session info` | Reaches your Mac | Only the terminal's own Session. A program isn't told about your other Sessions |
| `batty session rename`, `batty session set`, `batty session mute`, `batty session unmute` | Reaches your Mac | |
| `batty session remind`, `batty reminder list`, `batty reminder cancel` | Reaches your Mac | |
| `batty tab rename` | Reaches your Mac | |
| `batty terminal show` | Reaches your Mac | It shows other terminals of the same server, the first in front, and works only in a remote terminal |
| `batty pane split` | Reaches your Mac | It opens a terminal of the same server beside this one. `--wait` and `--notify` work as from a local terminal. `--view` opens a view of this server. `--pane` takes a Pane that this terminal opened. `--server` is refused there |
| `batty tab new` | Reaches your Mac | It opens a terminal of the same server in a Tab at the end of this terminal's Pane. `--background`, `--wait` and `--notify` work as from a local terminal. `--pane` takes a Pane that this terminal opened |
| `batty pane wait`, `batty pane state`, `batty pane close` | Reaches your Mac | Only for what `batty pane split` or `batty tab new` opened from this terminal, and not with `--self` |
| `batty tab close` | Reaches your Mac | It ends and closes what this terminal opened. It disconnects another Tab of this server in the terminal's Session, and with `--self` the terminal's own |
| `batty pane output` | Reaches your Mac | The same Panes and Tabs only. The server's Belfry answers this one |
| `batty server start`, `batty server serve` | Reaches your Mac | They run the server in a Pane beside this one, on this server and without a Batty there. `--open` also shares the port on your tailnet while it runs and opens the page in your browser; `--tailnet` only shares it. Without them nothing is shared. `serve` always uses Batty's built-in server there. `--url` and `--engine photon` are refused there |
| `batty server list`, `batty server wait`, `batty server stop` | Reaches your Mac | Only servers started that way, from any remote terminal of this server. The server's Belfry answers these; `stop` also closes the Pane if this terminal opened it |
| `batty server restart`, `batty server share`, `batty server unshare`, `batty server tailnet` | Acts on the server | Only for a Batty that is open there and its own Servers, not for servers started in a remote terminal |
| `batty new` | Reaches your Mac | It opens a new Session with a shell of the same server, in a folder there. `--no-wait` is refused there |
| `batty background list`, `batty background apply` | Reaches your Mac | The Session, or with `--tab` or `--pane` a Tab of the same server or a Pane that holds one. A Pane's new background replaces those of its Tabs on that server; other Tabs keep their own |
| `batty project create` | Reaches your Mac | Only with `--from-session`, which saves the terminal's Session. For any other Project, **File > Open Project > Projects…** on your Mac |
| `batty project edit` | Reaches your Mac | Only for the Project that the terminal's Session belongs to. For others, **File > Open Project > Projects…** on your Mac |
| `batty project list` | Reaches your Mac | Only the Projects that you opened on this server, or that were saved from a Session there. For all of them, **File > Open Project** on your Mac |
| `batty project open` | Reaches your Mac | Only a Project that `batty project list` shows there, once you have approved its startup commands. `--new` and `--server` are refused |
| `batty session focus`, `batty tab focus`, `batty pane focus` | Reaches your Mac | Only from a terminal of the same server, and only to another one of it. They never bring Batty to the front: `batty notify` gets your attention |
| `batty pane hide`, `batty pane show` | Reaches your Mac | Panes of the terminal's own Session |
| `batty session close` | Reaches your Mac | Only the terminal's own Session, and only if all its Tabs and views are of this server. It disconnects them |
| `batty bell list`, `batty bell clear`, `batty bell jump` | Reaches your Mac | Only rows of this server's Tabs in the terminal's own Session. `--all` is refused there |
| `batty remote servers`, `batty remote list`, `batty remote output`, `batty remote usage`, `batty remote open`, `batty remote attach`, `batty remote set`, `batty remote terminate` | Refused | `belfry list`, `belfry output`, `belfry limits`, `belfry create`, `belfry tag`, `belfry describe` and `belfry close` on the server; **Window > Show Remote Terminals** on your Mac to open a terminal in a Tab |

`batty new`, `batty project list`, `batty project open`, `batty project create`, `batty project edit`, `batty status`, `batty ping` and the `batty server` commands take `--on host`, which uses the server's Batty on purpose; the command says so, and doesn't start Batty there if it isn't running. With `--from-session` it also needs `--session` and the id of a Session in that Batty, because a remote terminal isn't in one.

From a remote terminal, `batty project create --from-session` and `batty project edit` take the name, color, symbol, Themes, **Shared**, opacity, and a picture by `--background-set` and `--background-image`. `--path` is the Project's folder on that computer. A new Project without it gets the folder that the Tabs share; `edit` changes it only for a Project that you opened on that server, and you approve its startup commands again after that. They refuse `--startup-command`, `--layout`, `--layout-json`, `--preset`, `--background-id`, `--background-digest` and `--background-file`, and say why. Set those in the Project Editor. `batty background list --set <name> --json` adds a description of each picture, for an agent to choose by.

`batty terminal show <id>` opens that terminal beside the one it runs in and brings it to the front, or says within a few seconds why not. So you can ask an agent to bring a terminal forward. `<id>` is the full id that `belfry create` prints; up to eight can follow each other in one command. `--observe` opens it only to watch. `--reason` is for a Mac with Batty 1.6.10 or older, which still asks you first and shows it: the question is in the speech bubble on the asking terminal's Tab, or Control-click that Tab > **Review Request…**. `--split right` splits the Pane and stacks one for each terminal on the right, instead of opening Tabs; `--split down` opens one terminal in a Pane below. It prints the new Tab's id, or with several ids a line for each terminal with its id and its Tab's. An agent starts such a terminal with `belfry create --as-parent -- <command>`, so that it belongs to your Mac; a terminal started without `--as-parent` belongs to the server, and your Mac usually can't see it. That needs Belfry 0.4.0 or later on the server. `batty pane split` and `batty tab new` refuse `--command "belfry attach …"` without `--new`, which can't show a terminal of this server, and name this command instead. With `--new` it starts a terminal on another machine, and runs.

`batty pane split --command "make test"` opens a Pane beside the terminal and runs the command there, on the server, in your login shell. It prints the Pane's id. An agent uses it for a command that needs you: it should tell you which Pane and what to answer, and never answer for you. `--horizontal` and `--vertical` choose the side, and `--cwd` the folder; without it the Pane starts in the terminal's folder. `batty pane wait --pane <id>` waits for the command and gives its exit code, and `batty pane state --pane <id>` says whether it runs. `--wait` does both in one: it opens the Pane, waits, and gives the exit code; `--timeout` counts from the start of the command, which gets up to 30 seconds more to start. `--notify` rings the Bell Feed when the command ends, for example with "make exited 0", on each Mac that shows the terminal. After `--wait` the Pane shows the ended command and not a shell, unlike a local one. The Pane stays open with the output after the command has ended. `batty pane close --pane <id>` ends what runs in it, a command only with `--force`, and takes the Pane away without a question. It closes only the Tab that the program opened: if you added Tabs to that Pane, the Pane stays with them. With Batty 1.6.10 on your Mac the command ends but the Pane stays, and `batty` says so. The command starts only once your Mac controls the new terminal, so nothing runs that you can't see. It needs Belfry 0.4.0 or later on the server. With **Requests from programs** set to **Never** nothing opens, and `batty` names the setting. A server starts only a few new terminals at once and then a few each minute; over that, the command says when to try again.

`batty pane split --view git-status` opens a view of the server beside the terminal; `process-status`, `system-metrics` and `logs` work too. Git Status shows the terminal's folder there, or the one of `--path`. Process Status follows the terminal, or shows the process of `--pid`. `--predicate` and `--level` filter Logs. With `--unique` a visible view of the same kind and server is used again. `batty pane close --pane <id>` closes a view that was opened from the same terminal. It needs Batty 1.6.11 or later on the server and on your Mac, and a Belfry on the server that offers the view's data; otherwise nothing opens and `batty` says why.

`batty tab new --command "make test"` does the same as `--command` above in a new Tab, the last one of the terminal's Pane. The Tab is selected, but the Pane and the Session you type in stay. With `--background` the Tab in front stays too, and the command runs all the same. `batty pane wait --tab <id>` and `batty pane state --tab <id>` take the id that it prints, and `batty tab close --tab <id>` ends what runs in it and closes the Tab. `--cwd`, `--wait`, `--timeout` and `--notify` work as for a Pane. It needs Batty 1.6.11 or later on the server and on your Mac: an older Batty on your Mac refuses it without asking you, and the command isn't run.

`batty new [<folder>]` opens a new Session with a shell of the server, in that folder of the server; without one it is the terminal's folder. The Session is the last one in the window of the terminal you run it in. It is selected only if the focus of that window is in a terminal or view of the same server, and Batty never comes to the front. It prints the ids of the new Session and of its terminal. `batty tab close --tab <terminal id>` ends that shell and closes its Tab, and the Session with it. New Sessions count with new Panes and Tabs, ten a minute for each server. It needs Batty 1.6.11 or later on the server and on your Mac: with an older Batty on your Mac nothing opens, and no terminal is left.

`batty tab close` also closes a Tab that you opened, if it is on the same server and in the terminal's Session: `batty list` gives the ids. That only disconnects your Mac. What runs in the Tab goes on running on the server, and **Window > Show Remote Terminals** opens it again. `batty tab close --self` closes the terminal's own Tab, and `batty session close --self` its Session. A Session with a Tab or view of your Mac or of another server can't be closed this way. A close is refused if the focus would then go to a terminal on another computer, or from a text field to a terminal, and so is one of the last Tab or Session in Batty. A Tab that runs a command needs `--force`.

`batty bell list` prints the Bell Feed rows of the server's Tabs in the terminal's Session. Of the Session's other rows it gives only the number, and it says nothing about other Sessions. Where the text came from a program on your Mac, the row says that the text is withheld. `batty bell clear` marks those rows read, or with `--tab` those of one Tab. `batty bell jump` goes to the Tab of the newest unread one, under the same rule and limit as `batty tab focus`.

These closes and the Bell Feed commands need Batty 1.6.11 or later on the server and on your Mac.

`--pane <id>` puts the new Pane beside another one, or the new Tab in it. The id is one that `batty pane split` or `batty tab new` printed in the same terminal, or the terminal's own. A Pane that you opened is refused. It needs Batty 1.6.11 or later on the server and on your Mac: an older Batty on your Mac refuses it, and the command isn't run. The new Pane or Tab takes the focus only from a terminal of the same server.

`batty pane focus`, `batty tab focus` and `batty session focus` move the focus inside the terminal's own Session. **With them a program on a server never gets what you type for another computer.** Only `batty terminal show` may take the focus from there. So they work only when the focus of the Batty window is in a terminal or view of the same server, and they move only to another one there. They are refused while you work in a terminal on your Mac or on another server, or in a text field, and while a sheet or picker is open. They never bring Batty to the front: while you are in another app or window, you find the focus moved when you come back. A server can move the focus six times a minute. `batty pane hide` and `batty pane show` work on every Pane of the Session. The last visible Pane can't be hidden, nor the Pane with the focus if what you type would then go to another computer. These five commands need Batty 1.6.11 or later on the server and on your Mac.

`batty pane output --pane <id>` prints the last lines of a Pane or Tab that was opened this way, as in a local terminal: 100 lines, or up to 1,000 with `--tail`. That includes what you typed there, unless the program hides it, such as a password. It works while the command runs and after it has ended, until the server removes the terminal. The text comes from the server and not from your Mac, so **Never** doesn't turn it off, and it needs Batty 1.6.11 or later on the server only. It is what the program printed and not what the screen shows: text that has been cleared from the screen is still in it, and a full-screen program such as `vim` looks broken. No other terminal can be read this way.

`batty status` and `batty ping` name your Mac and its Batty version when it takes requests from the terminal, with exit code 0. Otherwise they say why not. They leave out a Batty on the server; `--on host` asks that one. With `--json`, an answer from your Mac has `answeredBy`, with the Mac's name and its Batty version.

These exit codes have a meaning of their own in a remote terminal:

| Code | Meaning |
|---|---|
| 3 | No Batty controls the terminal, or Belfry isn't answering. |
| 4 | You declined, or your Batty refused or couldn't do it. For the `pane` commands also: no such Pane was opened from this terminal. |
| 5 | No answer came. The message says whether it may have been done. |
| 11 | Another request is waiting, or there were too many. |
| 12 | You haven't decided yet. You still can. |
| 14 | `batty terminal show` showed some of the terminals and not the others. The output names them. |

`batty capabilities --json` gives the same answer for each command as `remoteTerminal`, and the MCP server lists only the tools that work there. It asks the Batty on your Mac what it can do, for 4 seconds at most: a command that an older Batty there can't do is marked `refused`, and `client` in the JSON names your Mac, its Batty version and the reason. If your Mac sleeps or isn't connected, nothing is left out. The MCP server follows the same answer, and after an update of Batty on the server it reloads its tools with the next call and tells the agent; an MCP server that was started before Batty 1.6.11 needs one restart of the agent. A tool that can use either Batty has `on`, with `host` for the one on the server. Codex doesn't pass its MCP server what it needs to reach your Mac: there, use `batty` in Codex's shell.

## Send feedback

Tell us how the preview works for you: [open a Remote Terminals feedback issue](https://github.com/brennanMKE/Batty/issues/new?template=remote-terminals-preview.yml) on GitHub. Issues are public, so don't paste terminal output, tokens or addresses that may hold secrets.
