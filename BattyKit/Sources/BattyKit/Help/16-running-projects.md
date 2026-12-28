# Running Projects (Batty Beta)

This page is about Batty Beta. In Batty, a Project that opens on a server works as [Remote Terminals](14-remote-terminals.md) says, and so it does in Batty Beta when the server's Belfry is older than 0.4.0.

A Project that opens on a Paired Server runs there, whether Batty shows it or not. When you open it and its Session isn't open here already, Batty asks the server first:

- **If it runs, Batty shows what runs.** Each running terminal gets a Tab with its name, at the place that it had, also when you moved Panes or added Tabs while the Project ran. No startup command runs, and Batty doesn't ask about any. That is so too when you changed the Project meanwhile, or started it from another Mac: the new layout and commands count the next time the Project starts.
- **If the server restarted since it ran,** opening it brings back every Tab that it had, as **Start Project Again** does. A later part of this page says more.
- **If nothing of it runs otherwise, the server starts all of it, once.** That includes the Tabs you don't see yet. If the startup commands are new or changed, Batty asks you first.

While the server is asked, a sheet says **Opening "*name*" on *server*…** after a second. If the server can't be reached, nothing opens and nothing starts. Batty says so and offers **Try Again**.

## With Batty and older versions of Batty Beta

They don't have running Projects. They look for each Tab's terminal by its position in the saved Project and don't see what you added with ⌘T. After a change to the layout, a Tab there can show another Tab's terminal, or start a second one. **Start My Own** always starts a second one, and can run the Tab's startup command again. So open the Project with this Batty Beta on every Mac.

If one of them started the Project and it still runs, Batty Beta shows its terminals too. They are all in the first terminal Pane, the oldest first. A Tab whose terminal doesn't run is missing, because Batty Beta starts only a whole Project. For the saved layout, end all its terminals and open the Project again.

## Startup commands

The server types each startup command into its terminal as soon as the shell starts, also in the Tabs that aren't on screen.

- If your login script asks a question, for example whether to update something, it can take the command as its answer, with an older Belfry or in one of the shells named below. Such a question shouldn't come up in a Project's terminals.
- If the server has Belfry 0.4.2 or later, a command can have 4,096 bytes, all its lines together, and tab characters. With an older Belfry it can have 1,000 bytes and no tab characters. Otherwise Batty names the Tab and starts nothing. Choose **Edit Project…** to change it, or **Open Without Running**.
- **"The startup command didn't run: the shell on *server* could have changed it."** Some shells, for example `sh` and the `bash` that comes with macOS, take what the server types as single keys. A command with a tab character, or one of 1,000 bytes or more, could then arrive changed, so Belfry leaves it out. Its Tab says so until you type there. Point at the sentence to see the reason. Type the command yourself, or change it in the Project for the next start.

## In the Session

- **⌘T, ⌘D, ⇧⌘D and Duplicate Tab** make a terminal that belongs to the running Project. The next time you open the Project, here or on another Mac, it is there too, without changing the saved Project.
- **Your Panes and Tabs stay as you arrange them.** New Tabs and Panes, their sizes and two Panes that you swap are kept with the running Project a moment later. The next time you open it, here or on another Mac, they are there. The saved Project doesn't change; **Update Project** saves them in it. Changes that you make while the server is out of reach are kept, and sent when it is back, if the Project still runs.
- **Which Pane has the focus, which Tab is in front and which Panes are hidden** isn't kept. Nor are Tabs and views of this Mac.
- **⌘W** or **⌥⌘W** closes the Tab, and the terminal keeps running, also when only you use it. The Tab is back at its place when you open the Project again. So does everything when you close the Session or quit Batty Beta. To see it, open the Project again. After you quit, the Session also comes back by itself, as the next part says.
- **End Remote Terminal…**, or a program that ends in the Tab in front of you, takes the Tab out of the running Project.
- **A program that ended while you didn't look** keeps its place. If something else of the Project still runs when you open it again, the Tab is back, says **Ended** with the exit code and shows the last output. It comes back until you close it or restart it.
- **When everything has ended,** choose **File › Start Project Again**, or open the Project. The next part says what is different.
- **A Project has one Session.** Opening it again brings that Session to the front, also with ⌥, since two Sessions would show the same terminals.
- **Tab and Pane backgrounds** come from the Project as it is saved on this Mac. A Tab that was changed there since, or that was added later, has none.
- **Update Project** saves what you changed since the Session opened. If the Panes or Tabs were changed before that, while the Project was running, here or on another Mac, or if another Mac added a Tab since, saving asks which layout to keep: **Keep Mine** saves the Session's, **Use the Saved Ones** leaves the Project's as it is. **Save as Project** makes another Project; the Session stays with the running one.

## Restart an ended Tab

While something else of the Project runs, **Tab › Restart** starts the terminal of an ended Tab again, at the same place and with the same name. It is also in the Tab's context menu and in the Command Palette, in place of **Forget**. Nothing restarts by itself. The Tab's old output stays until the new terminal is there.

**Batty shows the startup command before it runs again.** It is the one that the Project was started with, even if you changed the Project since. Choose **Restart**, or **Restart Without Running** for a shell only. Both work a second after the question appears, and ↩ does nothing there. Batty doesn't ask when the Tab has no startup command, or when you approved this command for this folder with **Don't ask again**. A server with Belfry older than 0.4.4 doesn't name the folder, so there Batty always asks.

- **If another Mac restarted the Tab already,** Batty shows that terminal and starts nothing.
- **"This terminal hasn't ended yet on *server*."** Its program is still ending. Try again in a moment.
- **"Batty got no clear answer from *server*, so the terminal may have started again."** The connection broke. With Belfry 0.4.4 or later Batty first repeats the same Restart by itself, and the server never carries it out twice. Choose **Restart** again: Batty looks first, and asks before it runs a command.

### A Tab that never started

When the server can't start one of a Project's terminals, for example because it has too many or a folder is missing, the others start all the same. The Tab without a terminal says **"Not started on *server*."** and why. On another Mac, or after you open the Project again, only the first sentence is there.

**Tab › Start** starts that Tab alone, at its place and with its name. It works as Restart does: Batty shows the startup command first unless it is approved, and starts it once, also when you do it on two Macs. Nothing starts by itself when the server has room again. If you close the Tab, it leaves the running Project; the saved Project stays as it is.

Such a Tab isn't there after you quit and open Batty Beta again. Close the Session and open the Project, and it is back. **Update Project** asks before it would save the Project without it.

## Start a Project again

When nothing of a Project runs any more, its Tabs say why, and **nothing starts by itself.** **File › Start Project Again** starts it. It is also in the Session's menu in the Sidebar, in the Tab's context menu and in the Command Palette.

**"*server* restarted. This Project's terminals ended."** Belfry was stopped there, or the server's Mac restarted. Start Project Again brings back every Tab that the Project had, also those you added with ⌘T, in the same Session, with their names and places. A Tab that you closed comes back too: it is the last one in the first terminal Pane. What ran in the Tabs and their output are gone. Your other Tabs in that Session aren't touched.

- **Batty shows the startup commands before they run again.** They are those that the Project was started with, even if you changed it since. Choose **Start Again**, or **Start Without Running** for shells only. Both work a second after the question appears, and ↩ does nothing there. Batty doesn't ask when there are no commands, or when you approved each of them for its folder with **Don't ask again**. A server with Belfry older than 0.4.4 doesn't name the folders, so there Batty always asks.
- **Opening the Project does the same,** also when its Session isn't open here any more. Then it comes back in a new Session with the layout that it ran with.
- **If you changed the Project since it started,** its folder or its startup commands, opening it asks which start you mean. **Start Again** brings back the Tabs with the commands that they had. **Start as Saved** starts the Project as it is now, in a new Session. Tabs, names and backgrounds that you didn't save to it are gone then. If its commands aren't approved, Batty shows them next. A change of the layout alone isn't asked about, and the old layout comes back. **Start Project Again** never asks this: it always brings back what ran.
- **If another Mac started it again already,** Batty shows those terminals and starts nothing.
- **"2 of 5 Tabs couldn't start…"** names the Tabs and the reason. They stay as they were, and you can start each with **Restart**, or with **Start** if it never had a terminal.
- **"Batty got no clear answer from *server*, so the Project may have started there."** The connection broke. With Belfry 0.4.2 or later Batty first repeats the same start by itself, and the server never carries it out twice. Choose **Start Project Again** again: Batty looks first, and asks before it runs commands.

**"This Project isn't running on *server* any more."** All its programs ended, or somebody ended the Project. The server keeps nothing to bring back then, so Start Project Again opens the Project as it is saved, with its usual question. For a Project that isn't saved on this Mac there is nothing to start.

**There is one Session of the Project after it.** When a Project comes back, whichever way, and a Session here showed those Tabs, that Session shows them again, and everything else in it stays. When the Project was started anew, it opens in a new Session, and that takes the place of the old one in the Sidebar:

- The name, color, Theme, background and mute that you gave the old Session go to the new one.
- The old Session's ended Tabs close with their last output, and with names and backgrounds that you gave them and didn't save. To keep those for the next time, choose **Update Project** in the old Session before you open the Project.
- **The old Session stays beside the new one** if it has anything else: a Tab on this Mac or on another server, another remote terminal, a Reminder that is set or due, or a Pane such as Git Status that the new one doesn't have. It also stays if it is the only one in its window, and if a script or an AI agent opened the Project with `batty-beta project open` while the old Session had Tabs, names or backgrounds that you didn't save.

## Detach and attach

**Detach Project** puts a running Project aside: its Session closes, and everything keeps running on the server. It is in the **File** menu, in the Command Palette, and in the Session's menu in the Sidebar in place of **Close**. The programs in its Tabs on this Mac end. If a program runs in one of them, Batty asks first ([When a program runs](04-tabs.md)).

To see the Project again, attach to it. **Attach starts nothing and types nothing.** It shows what runs, with the same Tabs, names and places. You can also open the Project as usual: if it runs, that is the same.

- **File › Attach Project** lists the Projects that run on your Paired Servers. One with a check mark is open here, and choosing it brings it to the front. The Command Palette has them too.
- **Open Project,** the button below the Sidebar, shows them above your other Projects, under **Running on *server***, with the number of terminals and the name of the Mac that controls some of them. Click **Attach**, or select one and press ↩.

Nothing of this is shown while nothing runs.

| | On this Mac | On the server |
|---|---|---|
| **Detach Project** | The Session closes. Its Tabs on this Mac end. | Everything keeps running. |
| **Disconnect** (⌘W or ⌥⌘W) | One Tab of the Project closes. | Its terminal keeps running. |
| **Close,** for any other Session | The Session closes. Its Tabs on this Mac end. | Remote terminals that only you use end; the others keep running. Batty asks first when a program runs. |
| **End Remote Terminal…** (no shortcut) | One Tab closes. | That terminal ends. Batty asks first when a program runs or somebody else uses it. |
| **End Project** | The Session closes, unless it has other Tabs. | All of the Project's terminals end. |

**When a server doesn't answer,** Batty never says that a Project isn't running there. "**Running on *server* · can't reach it**" shows what ran when it last answered. "**Can't reach *server*, so Projects running there may be missing**" means that Batty has no list. If the server needs a sign-in, choose **Sign In…** beside it. "**Opens on *server* · not running**" is there only when the server said so.

If the Project ended meanwhile, Attach says that it isn't running any more, and starts nothing. Open it to start it.

## End a Project

**End Project on *server*…** ends all terminals of a running Project, with everything that runs in them. It is in the **File** menu, in the Command Palette, and in the Session's menu in the Sidebar, below **Detach Project**. Without a Session, right-click the Project under **Running on *server*** in **Open Project**. The saved Project stays as it is, and you can open it again to start it.

**Batty always asks first, and lists what would end.** Nothing ends until you click **End 4 Terminals** in that question. That button works a second after the question appears. ↩ does nothing there, so a key that you typed for a terminal can't end anything. ⎋ cancels.

- Beside each terminal, the question says whether an agent works in it, who else controls or watches it, and whether something is running. A program in the background isn't seen, and it ends too.
- **Terminals that you or another Mac added** to the Project end as well.
- **What the server doesn't let this Mac end keeps running.** The question names it, and the Session stays open for it. You can change that in Belfry on the server, under Devices.
- **Other Tabs stay.** With a Tab on this Mac or on another server in it, the Session stays open.
- **Tabs that were added since the Project started are counted,** since the saved Project may not have them. **Update Project…** closes the question, ends nothing and opens the Project Editor, so you can save them first. When nothing was added but Panes or Tabs were changed otherwise, the question says that instead.
- **"This Project changed."** While the question was up, a terminal was added, an agent or another Mac began to use one, or the Project was started again. Nothing has ended yet: look at the list again.
- **"*server* didn't answer. These still run."** The request got lost. Batty sends it again only if you say so.
- **"Batty got no clear answer from *server*, so the Project may have ended there."** Batty sends nothing more. The Tabs say what became of them once the server answers.

**For scripts and AI agents** there is `batty-beta remote terminate --project "My Project" --server cameron`. Batty shows no question for it, so it is refused until you turn on **Let agents open remote terminals as controller** under Remote Terminals (Preview) in Settings. Without `--force` it ends nothing when something is in use, and lists what would end. With `--force` it ends that too, unless the Project has changed or something in it is newly in use since the list. If you stop the command before the request goes to the server, nothing ends. Exit code 0 means that all of it has ended, 4 that it hasn't or not all, and 5 that Batty can't tell.

A program can take a few seconds to end. If you open the Project again at once, also on another Mac, Batty waits until the old terminals are gone and then starts it. If they take longer, it says "*server* is still ending this Project. Try again in a moment."

## When you quit and open Batty Beta again

If **Keep terminals running when Batty quits** is on in **Settings › Advanced › Terminals**, the Session comes back with its Tabs, and they connect by themselves. Batty then asks the server what became of the Project. **It starts nothing, ends nothing and types nothing.** It asks again when the server was out of reach or your Mac was asleep.

- **A Tab that you typed in** can be typed in again, unless another Mac, or another program on this Mac, has control now. A Tab that only watched goes on watching.
- **A terminal that was added elsewhere**, for example with ⌘T on another Mac, gets a Tab: the last one in its Pane, or in the first terminal Pane if Batty doesn't know that one. It isn't selected, and **it only watches at first,** also when it says "Observing · no one in control". You may be typing on the other Mac, so Batty takes control only when you ask for it. Choose **Tab › Take Control** to type there.
- **A Tab that you closed** stays closed. Its terminal still runs: close the Session and open the Project again to see it.
- **A program that ended meanwhile** has its Tab, with the exit code and the last output, until you close it.
- **"*server* restarted. This Project's terminals ended."** or **"This Project isn't running on *server* any more."** The Tabs stay, with the last output if the server still has it. Choose **File › Start Project Again**.
- **"This Project was started again on *server*. Open it to see it."** Somebody ended it and started it anew, for example on another Mac. Open it to see the new terminals.
- **If the server can't be reached,** the Tabs say so and connect once it answers. Batty doesn't take the Project for ended.

These sentences are above the terminal of each of the Project's Tabs, in full also in a narrow Pane. Other text there can be cut; the Tab's context menu has all of it.

If Keep terminals running is off, no Session comes back. The Project still runs on the server: open it again. Changes to its Panes that the server didn't have yet are gone then.

## From more than one Mac

- If the Project is open on another Mac, the Tabs that the other Mac shows are read-only here. Choose **Tab › Take Control** to type in one. Terminals that nobody controls are controlled from here.
- If the server doesn't let this Mac control another Mac's terminals, Batty says so once and lets you watch them. On the server you can change that in Belfry, under Devices.
- Batty and Batty Beta on one Mac count as two in the same way.
- If two Macs open the Project at the same moment, it starts once.
- **Your Panes never move because of another Mac.** What was rearranged there shows the next time you open the Project. If you both rearrange, new Tabs and Panes of both are kept; if you both changed the Splits, those that were saved first stay.
- **A Tab that was added on another Mac appears here by itself,** within a few seconds with Belfry 0.4.5 on the server and within a minute with an older one. It isn't selected and only watches. It is often the last one in the first terminal Pane, and is at its own place the next time you open the Project.
- **A Tab that ended on another Mac** says **Ended** and stays with its last output until you close it.
- A Mac that the server doesn't let control terminals can arrange Panes, but only for itself, until you close the Session.
- **On a Mac that doesn't have the Project saved,** you can attach to it all the same. The Session has its name, color and symbol, but not its Theme and backgrounds. Nothing is saved on that Mac, so **Edit Project** and **Update Project** aren't there. **Save as Project…** makes a separate Project, and the Session stays with the running one. To start the Project, open it on a Mac that has it.

## If something goes wrong

- **"Batty got no clear answer…, so the Project may have started there."** The connection broke while the Project was starting. Open it again when the server answers: Batty then shows what runs. If the server has Belfry 0.4.2 or later, Batty first repeats the same start by itself, and the server never carries it out twice. That is so too when you open the unchanged Project again within 8 minutes, until you quit Batty Beta.
- **"The Project started on *server* and has ended already."** Its programs ended before Batty could show them. Open it again to start it once more.
- **"The Project started on *server* when you opened it before, and has ended since."** This is what became of an open that got no clear answer. Nothing was started now. Open it again to start it once more.
- **"*server* was restarted while it was starting this Project."** Some of its startup commands may have run, and nothing of it runs now. Open it again to start it.
- **"2 of 6 Tabs couldn't start…"** names the Tabs and the reason. The others are open. Choose **Tab › Start** in one of them to try that one again.
- If Belfry was stopped on the server, or the server's Mac restarted, the Project no longer runs. **File › Start Project Again** brings its Tabs back. So does opening the Project. It asks first when the Project was changed since it started.

## From the command line

`batty-beta project open` works in the same way. If the Project already runs, the command says that nothing was started, and `--json` has `"attached": true`. What you should know about the Session is in `"note"`, or on standard error without `--json`. `--new` doesn't open a second Session of a Project that runs on a server. After a restart of the server it brings the Tabs back too. If the Project was changed since it started, nobody is asked which start is meant: it starts as it is saved, and `"note"` says so.
