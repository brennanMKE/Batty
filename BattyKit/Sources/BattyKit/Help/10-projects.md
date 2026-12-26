# Projects

A **Project** is a saved recipe for a session: a name, a root folder, a session color and symbol, the pane layout and what each pane shows, and for every tab its directory and an optional startup command. Opening a Project builds that session for you in one step. Batty never captures a session into a Project on its own; you save one explicitly.

## Creating a Project

- **File ▸ Open Project ▸ New Project…** opens the Project Editor on a blank Project.
- **Projects ▸ Save Session as Project…** starts from the session you are looking at, capturing its layout, panes and tabs. Right-click a session in the sidebar and choose **Save as Project…** for the same thing.
- If the session was opened from a Project, the Projects menu and the sidebar menu also offer **Update "Name"…** to replace that Project's layout and tabs. To keep it as a separate Project instead, use **Projects ▸ Save Session as New Project…** or, in the sidebar menu, **Save as New Project…**.
- **File ▸ Open Project ▸ Projects…** opens the Projects window listing your Projects. When the current session was opened from a Project, that Project is selected. Click one to edit, reorder, or delete it, or click **New Project…** (or press ⌘N in that window) to start one.

In the editor, set the name, the **Folder**, the **Color** and **Symbol**, then click panes in the layout to choose what each one shows and to add **Tabs**. **Copy from current Session** fills the layout from the session you have selected. Click **Save**, then **Open** to open it.

The **Folder** is checked when the Project opens, not when you save it. If the folder isn't on this Mac, for example because its drive isn't connected, the editor shows a warning and still saves your changes. If the folder is on a disk or server that doesn't answer, opening the Project says so after a few seconds. A Project that opens on another computer doesn't need a folder here at all.

## Opening a Project

- **File ▸ Open Project ▸ *name*** opens that Project; the submenu lists your Projects by name. **Projects…** and **New Project…** sit below your Projects in the submenu. To pick a Project from the keyboard, use **Open Project…** in the Command Palette or the Sidebar's Open Project button.
- The briefcase button at the bottom of the sidebar, next to `+`, opens the same picker.
- The Command Palette lists **Open Project…** and one **Open Project: *name*** row per Project.
- [Open Quickly](05-shortcuts.md) lists your Projects too (see below).

Return opens the Project as a new session, or switches to its session if one is already open. `Option-Return` opens another copy instead. In the picker, `Cmd-E` edits the highlighted Project and `Cmd-N` starts a new one.

## Open Quickly

If you have saved Projects, Open Quickly also lists them: type a Project's name and press Return to open it as a Session (or switch to it if it is already open); Option-Return opens another copy, or press Option-Return on one of its Session's Tabs.

## Startup commands

Each tab can have a **Startup command**, typed into that tab's shell once the shell is ready. When the command exits, the tab stays open at the prompt. The **Run startup commands when the Project opens** switch in the editor turns them on or off for the whole Project.

Commands run like typed input, so Batty asks first. The confirmation sheet lists every command with the folder it runs in, and appears the first time you open the Project and again whenever a command or its folder changes. A folder on a server starts with the server's name. A character that can't be seen in a folder's name is written out, as in `\u{200B}`. Choose **Run Commands** or **Open Without Running**. **Don't ask again until the commands change** is on by default, so the sheet stays away until you edit a command; turn it off to be asked every time. A Project that opens on a server, but this time opens on this Mac instead, asks separately: the sheet says why it opens here, and each approval counts only for its own place.

If a tab's shell never reports its directory, Batty can't tell it is ready and shows an orange warning triangle on that tab instead of typing the command. Click it to **Run Now** or **Dismiss**.

A command runs by itself only when the shell starts in its tab's own folder. If that folder is missing or isn't a folder, the tab opens in the Project's root folder instead and its command doesn't run. It doesn't run either when the shell can't enter the folder, or when your shell configuration, such as `.zshrc`, changes to another folder as it starts. The orange triangle then says why and offers **Copy Startup Command** and **Dismiss**. Your approval stays: once the folder is back, close the session and open the Project again.

On a server, a command runs only in a terminal that the Project has just started there. A terminal that was already running keeps its program, and nothing is typed. If the connection fails while a terminal starts, Batty sometimes can't tell whether the one it finds is new. It then types nothing, and the orange triangle says so. Check the terminal, then run the command yourself; **Copy Startup Command** copies it.

## Background

A Project can carry a terminal background. The **Background** row in the editor shows **Follows Settings** or what the Project sets, and **Edit…** opens a sheet with **Follow Settings**, **Custom for This Project** and the controls described in [Backgrounds and See-Through](11-backgrounds.md). A custom background with no image hides any image set in Settings.

Opening a Project gives its new session that background, as if you had chosen **Set Session Background…**. Its image is one picture behind all Panes, not one in each. Saving the Project doesn't change a session that is already open. **Clear Session Background** then follows Settings, not the Project.

Each Terminal Pane in the editor, and each of its Tab cards, has its own **Background** row. A Tab says **Follows Pane**, **Follows Project** or **Follows Settings** until you choose **Custom for This Tab** in its sheet. A change to a Pane's background replaces its Tabs' own, as the Pane's gear does in the Sidebar. Opening the Project gives each Pane and Tab the background it was saved with.

If the image can't be used, the Project still opens, without the picture but with its other settings. An orange warning triangle shows on the session's row, and the editor says to choose the image again.

An image whose file isn't on this Mac, because it was deleted or hasn't arrived from another Mac, stays in the Project: **Update "Name"…** saves your other changes and keeps it, on every Mac. To take it out, choose **None** in the background sheet of the Session, Pane or Tab, or another image, and update the Project.

**Save Session as Project…** keeps the session's background and copies its image into the Project. Each Tab keeps its own background, or else its Pane's, so a Pane's background becomes the background of every Tab in it. **Update "Name"…** replaces a stored background, the Project's or a Tab's, only if it changed since the session opened. **Copy from current Session** leaves the Project's background alone and drops the Tabs' backgrounds with the Tabs it replaces.

On a Shared Project, a Tab's choice of image syncs, but not the file. Another Mac uses its own copy if it has one, or downloads the image when you open the Project or show it in the editor, and shows the Tab without the picture until it arrives. Downloaded images are kept in a cache of at most 20 images and 500 MB; the least recently used go first, but never one in use. A Background Sets image downloads in every build. Any other image needs iCloud Drive image sharing, which is in Batty Beta only for now.

## Theme

The **Theme** row in the Project Editor, above Background, shows "Follows Settings" until you choose one. **Edit…** opens a sheet with a **Dark | Light** switch: pick a theme card, or **Follow Settings**, for each appearance separately. An appearance left on Follow Settings uses the theme from Settings.

Opening the Project gives its Session that theme. **Set Session Theme…** and **Clear Session Theme** still work on that Session afterward. **Update Project** and **Save as Project** save the Session's theme. **Copy from Current Session** leaves the Project's theme alone.

A Project is a snapshot of a Session. **Update Project** saves everything the Session shows: its Splits and their sizes, its Tabs with their names, folders and startup commands, which Panes are hidden, the focused Pane and each Pane's active Tab, mute, whether the Sidebar lists its Panes, and the backgrounds and theme at every level. Nothing reaches the Project until you save, and opening the Project again restores it exactly.

A Tab keeps its saved startup command when you move it, and after Batty relaunches with its terminals still running. If a saved command isn't on any Tab, because you closed that Tab or Batty can't tell which Tab it belongs to, the Project Editor lists it under **Startup commands** before you save. To keep it, type it into its Tab. `batty project edit <name> --from-session` stops without saving when Batty can't tell, and warns when the Tab was closed.

If the Project names a theme this version of Batty doesn't have, the editor marks it "not available" with a warning. The Session uses the Settings theme instead, and saving keeps the name.

## Shared

The **Shared** checkbox syncs a Project through iCloud to your other Macs signed into the same Apple ID. Its name, folder, color, symbol, layout, startup commands, theme and background settings sync; which Projects you opened last, which startup commands you approved and the background's image stay on each Mac, so choose the image on each Mac. For a Project that opens on your Mac, the folder path must exist on each Mac, or the Project is listed with a "Folder not found" note until it does. If iCloud cannot take the Project (for example it is over iCloud's size limit), Batty says why and leaves the Project unshared. A change made on another Mac also updates Sessions already open from that Project.

If a Project changes somewhere else while it is open in the Projects window, on another Mac or through `batty project edit`, the window shows the change. Your unsaved edits stay. If you both changed the same thing, **Save** asks whether to keep yours or use the saved one.

An open Session keeps its own Panes and Tabs when its Project changes. If you choose **Update** from such a Session, Batty keeps what was added to the Project since the Session opened, and says so above the name. If you changed the Session's layout too, **Save** asks which to keep and names what would go.

An agent or script can turn on **Shared** with `batty project create --shared` or `batty project edit <name> --shared`, and `--no-shared` turns it off.

In Batty Beta, a Shared Project's image also travels to your other Macs, through a **Batty Beta** folder in iCloud Drive. Batty copies only the image of a Project set to Shared, when you choose it or share the Project. If you turn off **Shared** or delete the Project, the other Macs keep what they have, and the copy in iCloud Drive is removed after 30 days once no Shared Project names it.

On a Mac still waiting for the image, the Project opens without the picture and the terminal is usable straight away. The Project Editor says "Waiting for" the image, with **Don't Use This Image** beside it. The picture appears when it arrives. If iCloud Drive is off, full, or not allowed in System Settings, Batty says so, and the rest of the Project still syncs.

## From the command line

`batty project list` prints your Projects (`--json` includes each Project's look and whether it is `shared`), and `batty project open <name> [--new]` opens one, or focuses its session if it is open. `--new` always opens another copy. If the Project has startup commands that need your approval, the prompt appears in Batty and the command waits for your answer. See the command-line docs for the full list of verbs and exit codes.
