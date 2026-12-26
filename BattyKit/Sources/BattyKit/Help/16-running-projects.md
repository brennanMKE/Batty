# Running Projects (Batty Beta)

This page is about Batty Beta. In Batty, a Project that opens on a server works as [Remote Terminals](14-remote-terminals.md) says, and so it does in Batty Beta when the server's Belfry is older than 0.4.0.

A Project that opens on a Paired Server runs there, whether Batty shows it or not. When you open it and its Session isn't open here already, Batty asks the server first:

- **If it runs, Batty shows what runs.** Each running terminal gets a Tab with its name, at its place in the layout that the Project had when it started. No startup command runs, and Batty doesn't ask about any. That is so too when you changed the Project meanwhile, or started it from another Mac: the new layout and commands count the next time the Project starts.
- **If nothing of it runs, the server starts all of it, once.** That includes the Tabs you don't see yet. If the startup commands are new or changed, Batty asks you first.

While the server is asked, a sheet says **Opening "*name*" on *server*…** after a second. If the server can't be reached, nothing opens and nothing starts. Batty says so and offers **Try Again**.

## With Batty and older versions of Batty Beta

They don't have running Projects. They look for each Tab's terminal by its position in the saved Project and don't see what you added with ⌘T. After a change to the layout, a Tab there can show another Tab's terminal, or start a second one. **Start My Own** always starts a second one, and can run the Tab's startup command again. So open the Project with this Batty Beta on every Mac.

If one of them started the Project and it still runs, Batty Beta shows its terminals too. They are all in the first terminal Pane, the oldest first. A Tab whose terminal doesn't run is missing, because Batty Beta starts only a whole Project. For the saved layout, end all its terminals and open the Project again.

## Startup commands

The server types each startup command into its terminal as soon as the shell starts, also in the Tabs that aren't on screen.

- If your login script asks a question, for example whether to update something, it can take the command as its answer. Such a question shouldn't come up in a Project's terminals.
- A command can have 1,000 bytes, all its lines together, and no tab characters. Otherwise Batty names the Tab and starts nothing. Choose **Edit Project…** to change it, or **Open Without Running**.

## In the Session

- **⌘T, ⌘D, ⇧⌘D and Duplicate Tab** make a terminal that belongs to the running Project. The next time you open the Project, here or on another Mac, it is there too, in the first terminal Pane, without changing the saved Project.
- **⌘W** closes the Tab, and the terminal keeps running. So does everything when you close the Session or quit Batty Beta. To see it, open the Project again. After you quit, the Session also comes back by itself, as the next part says.
- **End Remote Terminal**, or a program that ends in the Tab in front of you, takes the Tab out of the running Project.
- **A program that ended while you didn't look** keeps its place. If something else of the Project still runs when you open it again, the Tab is back, says **Ended** with the exit code and shows the last output. It comes back until you close it.
- **When everything has ended,** open the Project again to start it. If its old Session is still there, it stays beside the new one, with the last output. Close it when you no longer need it.
- **A Project has one Session.** Opening it again brings that Session to the front, also with ⌥, since two Sessions would show the same terminals.
- **Tab and Pane backgrounds** are missing when Batty shows a Project that already runs. The Project's own background is there.
- **Update Project** saves only what you changed since the Session opened. **Save as Project** makes another Project; the Session stays with the running one.

## When you quit and open Batty Beta again

If **Keep terminals running when Batty quits** is on in **Settings › Advanced › Terminals**, the Session comes back with its Tabs, and they connect by themselves. Batty then asks the server what became of the Project. **It starts nothing, ends nothing and types nothing.** It asks again when the server was out of reach or your Mac was asleep.

- **A Tab that you typed in** can be typed in again, unless another Mac, or another program on this Mac, has control now. A Tab that only watched goes on watching.
- **A terminal that was added elsewhere**, for example with ⌘T on another Mac, gets a Tab: the last one in the first terminal Pane. It isn't selected, and **it only watches at first,** also when it says "Observing · no one in control". You may be typing on the other Mac, so Batty takes control only when you ask for it. Choose **Tab › Take Control** to type there.
- **A Tab that you closed** stays closed. Its terminal still runs: close the Session and open the Project again to see it.
- **A program that ended meanwhile** has its Tab, with the exit code and the last output, until you close it.
- **"This Project isn't running on *server* any more. Open it again to start it."** Everything of it ended meanwhile, or the server was restarted. The Tabs stay, with the last output if the server still has it. When you open the Project, it starts in a new Session; then close the old one.
- **"This Project was started again on *server*. Open it to see it."** Somebody ended it and started it anew, for example on another Mac. Open it to see the new terminals.
- **If the server can't be reached,** the Tabs say so and connect once it answers. Batty doesn't take the Project for ended.

Both sentences are above the terminal of each of the Project's Tabs, in full also in a narrow Pane. Other text there can be cut; the Tab's context menu has all of it.

If Keep terminals running is off, no Session comes back. The Project still runs on the server: open it again.

## From more than one Mac

- If the Project is open on another Mac, the Tabs that the other Mac shows are read-only here. Choose **Tab › Take Control** to type in one. Terminals that nobody controls are controlled from here.
- If the server doesn't let this Mac control another Mac's terminals, Batty says so once and lets you watch them. On the server you can change that in Belfry, under Devices.
- Batty and Batty Beta on one Mac count as two in the same way.
- If two Macs open the Project at the same moment, it starts once.

## If something goes wrong

- **"Batty got no clear answer…, so the Project may have started there."** The connection broke while the Project was starting. Open it again when the server answers: Batty then shows what runs. If the server has Belfry 0.4.2 or later, Batty first repeats the same start by itself, and the server never carries it out twice. That is so too when you open the unchanged Project again within 8 minutes, until you quit Batty Beta.
- **"The Project started on *server* and has ended already."** Its programs ended before Batty could show them. Open it again to start it once more.
- **"The Project started on *server* when you opened it before, and has ended since."** This is what became of an open that got no clear answer. Nothing was started now. Open it again to start it once more.
- **"*server* was restarted while it was starting this Project."** Some of its startup commands may have run, and nothing of it runs now. Open it again to start it.
- **"2 of 6 Tabs couldn't start…"** names the Tabs and the reason. The others are open.
- If Belfry was stopped on the server, or the server's Mac restarted, the Project no longer runs. Opening it starts it again as it is saved.

## From the command line

`batty-beta project open` works in the same way. If the Project already runs, the command says that nothing was started, and `--json` has `"attached": true`. What you should know about the Session is in `"note"`, or on standard error without `--json`. `--new` doesn't open a second Session of a Project that runs on a server.
