# Terminal pane requirements

Non-negotiable behaviors that every pane must preserve, regardless of what
other features are added on top. These exist because the terminal inside each
pane is a live `ghostty_surface_t` (a real PTY + GPU-rendered AppKit NSView)
with rich input/output capabilities that go well beyond what a plain SwiftUI
view supports. Any work that adds new gestures, overlays, or event handlers to
the pane area **must** be verified against every item in this list.

Read `view-hierarchy.md` first. The hybrid SwiftUI / AppKit architecture is
the reason these requirements are non-trivial to satisfy simultaneously.

---

## 1. Pointer input

| Requirement | Why |
|---|---|
| **Left-click focuses the pane and routes the click to the terminal** | Ghostty uses the click to position the cursor, set focus for keyboard input, and fire xterm mouse-reporting sequences if the running program requests them. |
| **Right-click inside the terminal opens the system context menu** (or routes to Ghostty's context handler) | Some programs (e.g. vim) intercept right-click for their own menus via mouse-reporting. |
| **The Pane that gets the keyboard is the focused one, whichever button was pressed** | The package makes a terminal first responder on every button's press. `TerminalClickFocusMonitor` moves the Pane focus in the same event, and passes the right and the other buttons on unchanged (#1280). |
| **Mouse drag inside the terminal selects text** | Ghostty handles selection natively; the NSView's drag handling must not be preempted. |
| **Scroll wheel scrolls the terminal buffer** | Ghostty owns scrollback; SwiftUI scroll containers must not sit between the wheel event and the NSView. |

**Regression pattern:** Any transparent SwiftUI view with `.contentShape` placed above the terminal NSView will absorb pointer events before Ghostty sees them. See issues #0143 and the two failed fix attempts documented there.

---

## 2. Keyboard input

| Requirement | Why |
|---|---|
| **All keystrokes are forwarded to the focused terminal** | Ghostty handles every key event — including modifier-only keys, dead keys, IME composition, and control sequences — through `keyDown` on the NSView. Intercepting or swallowing key events breaks running programs. |
| **No keystroke reaches a terminal whose Pane isn't focused** | With a view Pane focused, `TerminalSurfaceFocuser.releaseKeyboard` makes the window the first responder, unless a text field of that Pane is, and `HostedTerminalView` stays out of the key view loop, so Tab does not lead back (#1144). |
| **Keys typed after a command that opens a sheet or a toolbar popover go to it** | It takes a moment to appear, and a quick Return would run what stands at the prompt. The command calls `AppStateStore.sheetOpens(on:)` and the sheet has `.takesTypeAhead()` (`PickerTypeAhead`, #1309; see "Typing before a sheet or popover is there" in `ui-features.md`). Only for a sheet the user asked for, and only once it is certain to open. A popover goes through `AppStateStore.togglePopover` (#1320). It may not come: then the terminal gets the text back within 2 seconds, but never a Return. |
| **Cmd-C / Cmd-V go through the Edit menu's `CopyDispatcher` / `PasteDispatcher`** | They act on the focused Pane's terminal (Copy through libghostty's `copy_to_clipboard` action), whatever the first responder is. Nothing may claim ⌘C/⌘V before the main menu: no libghostty keybind, keyDown monitor or SwiftUI gesture recognizer. |
| **⌘V and Exit Shell never reach the terminal behind an open toolbar popover** | While a popover has the keyboard (`PickerTypeAhead.popoverWithKeyboard`), Paste goes to its text field or nowhere, and Exit Shell's shortcut does nothing (#1363). The Edit menu's commands go through `TextEditingResponder.send`, never `sendAction(_:to: nil)`: that also asks the main window, whose first responder can be the terminal. |
| **No key for an open toolbar popover acts on what is behind it** | On macOS 26 it names the Window. `AppKeyMonitor.route` ends before the steps that look for the terminal with the keyboard (read-only hint, a Session's work, ⌘Return at a plain prompt, a waiting paste), and ⌘W closes the popover, not the Tab (#1363; see "When a toolbar popover has the keyboard" in `shortcuts.md`). A new step for terminal keys goes into `AppKeyMonitor.passToTerminal`. |
| **A paste never waits for the clipboard on the main thread, and keys keep their place behind it** | The clipboard can hold a promise that another app or Mac keeps late, or never. `SystemClipboard` is the only code that reads it, on its own queue. Copied files come before the text beside them, and are pasted as a drop of them on that Tab would be (#1179, #1055). Meanwhile `PasteRequests` holds the keys typed in that terminal and replays them after the text; ⌘ chords, the mouse and other Tabs aren't held. Escape cancels only once the "Waiting for the clipboard…" notice is up; before that it is held like any other key. If the paste fails, is cancelled or asks for confirmation, the held keys are thrown away and a Pane notice says so (#1096). |
| **A program reads the clipboard only once Batty's policy allows it, and nothing waits for it** | OSC 52 reads are put to `routeClipboardConfirmation` first; until it says yes the clipboard isn't touched, not even its types. An allowed read goes through `ProgramClipboard` to the same `SystemClipboard` as ⌘V, off the main thread. After 15 seconds, or when the Tab closes, the program gets an empty answer and later text is dropped. The package answers Kitty's clipboard reads (OSC 5522) with "not permitted"; a request for the list of types alone is answered, without contents. `SystemClipboard` reads one at a time, and only a read that takes over 250 ms lets the next one start: two reads of one `NSPasteboard` at once crash AppKit, and a program can ask in a loop (#1096). |
| **A mouse button never pastes the clipboard** | The wheel button and the side buttons reach libghostty as a middle click, whose default action pastes the clipboard past every check above. `TabRuntime` sets `middle-click-action = ignore`; a program that asked for the mouse still gets the click (#1176). |
| **IME (CJK input methods) work correctly** | Ghostty implements `NSTextInputClient` on the terminal NSView. The view must remain the first responder for text input; SwiftUI focus must not redirect the first responder away during composition. |

---

## 3. Drag and drop onto the terminal

`TerminalHostView`, the persistent AppKit host, is the only drag destination over the terminals, registered for `.fileURL` and for file promises. Each surface view's own upstream registration is removed when it is created (`TerminalHostStore.terminalView(for:windowID:)`, #0748), so the host routes the drop itself: to the visible Tab under the pointer (`terminalTab(at:)`), in any Pane, with a hover highlight on that Tab. **These must not be blocked by any Batty overlay.**

| Drag type | Behavior |
|---|---|
| **Files / folders from anywhere that gives a file URL** (Finder, Open dialog, path bar) | Each path is single-quoted (`FilePathInsertion.dropped`; what each Tab gets is decided in `AppStateStore.insertion`), joined with spaces plus a trailing space, and sent through the Tab's paste path (`tab.terminal.paste(text:)`). |
| **The same, on a remote Tab** | The path as the server knows it (`RemoteFilePath`): the Project's remote folder, else the server's home folder, else the same path. The file isn't sent. A temporary file inserts nothing and shows a Pane notice. The drop never waits for the server (#1055). |
| **A file promise** (a photo from Photos: no file yet) | On a remote Tab the drop is taken only to show that notice; the promise is never kept. On a local Tab, and on a server that is this Mac, refused like text. So is one that comes with text, and any drag that starts in Batty (`draggingSource`), such as a Pane's handle. |
| **Text, URLs, image data** | Refused: `draggingEntered` returns no operation, so there is no highlight and nothing is inserted. |
| **Image files** | A file like any other. |

**Regression pattern:** Any SwiftUI `.onDrop` or AppKit `NSDraggingDestination` registered on a view that sits **above** the terminal NSView in AppKit's z-order will claim the drag session before Ghostty's NSView sees it — even if the registered UTTypes don't include the dragged type. SwiftUI's `.onDrop` in particular registers its backing NSView broadly at the AppKit level; the declared Swift UTType filter is applied after the drag session is claimed. This is the mechanism that broke file drops in issues #0143 attempts 1 and 2. Re-registering the surface view itself (for example after a libghostty bump) bypasses Batty's routing the same way (#0748).

---

## 4. Pane chrome overlays

Batty adds its own overlays on top of the terminal:

| Overlay | What it must NOT do |
|---|---|
| Focus border (accent stroke) | Must use `.allowsHitTesting(false)` — already correct. |
| Bell flash border | Must use `.allowsHitTesting(false)` — already correct. |
| File-drop highlight (`isDragHovering` stroke) | Must use `.allowsHitTesting(false)` — already correct. |
| Pane notice (`PaneNoticeView`: a copied path, #1040; a file that is only on this Mac, #1055; a program is asking, #1044; waiting for the clipboard, #1096; a remote Tab's server isn't answering, #0921) | Must use `.allowsHitTesting(false)`, a plain fill (no material), and never take focus or change layout — already correct. |
| **Pane-swap drop target (#0127)** | Must not claim drags of types other than its own UUID string; must not absorb pointer events; see #0143 for the unsolved problem. |

**Rule:** Every overlay added to the pane body must carry `.allowsHitTesting(false)` unless it has an explicit, tested reason to receive input. A view that receives input must be proven not to intercept any of the events in sections 1–3 above.

**Every new overlay gets a case in `TerminalCoverPictureTests`** (#1314). It compares pixels of the real `SessionDetailView`, with a flat color in the place of each terminal, and fails when something that `PaneView` draws covers more of the terminal than it should. A test that reads the terminal's text can't see that (#1313). What is drawn only in some state, such as while a Tab observes a remote terminal, needs a case in that state: for remote Tabs that is `ObserverPictureTests`. Sheets and popovers are windows of their own and need none.

---

## 5. The AppKit z-order constraint

The terminal NSView is a subview of its window's `TerminalHostView`, which `TerminalHostInstaller` puts into the SwiftUI tree as the first child of `SessionDetailView`'s `ZStack`. This means:

- **What is drawn follows SwiftUI's order.** Everything a `PaneView` draws, its `.background`s too, is over the terminal. An opaque fill there hides it (#1313; see `docs/view-hierarchy.md` §4).
- **Event dispatch doesn't have to.** Which AppKit view gets a drag depends on the NSViews SwiftUI makes, not on what is seen on top.
- A SwiftUI `.overlay` is rendered by SwiftUI's own NSView container, which may be **below** the terminal NSView in AppKit's z-order even though it renders on top visually.

**Consequence for drag and drop:** AppKit's drag routing (`NSDraggingDestination` dispatch) follows AppKit's z-order, not SwiftUI's visual z-order. A SwiftUI overlay that appears visually on top of the terminal may still receive drags **before** the terminal NSView only if its backing NSView is actually above the terminal NSView in AppKit's subview list — which is not guaranteed and depends on insertion order.

Any feature that needs to intercept drag events above the terminal NSView must do so at the AppKit level (a custom `NSView` subclass registered as `NSDraggingDestination`) with explicit type filtering at the AppKit level (not in a Swift closure) so that non-matching drag types fall through cleanly.

---

## 6. Checklist for pane-area feature work

Before marking a pane-area feature complete, manually verify:

- [ ] Clicking inside the terminal focuses it and routes the click (text cursor moves, mouse-reporting programs respond).
- [ ] Dragging text inside the terminal selects it.
- [ ] Scroll wheel scrolls the buffer.
- [ ] Dropping a file from Finder onto the terminal inserts its path at the prompt.
- [ ] Dropping a file onto a remote Tab inserts the server's path; dragging a photo from Photos onto a local Tab is refused.
- [ ] Dropping text onto the terminal is refused (no highlight, nothing inserted).
- [ ] Dropping a file onto the other Pane of a split lands in that Pane's visible Tab.
- [ ] The keyboard types characters into the focused terminal.
- [ ] IME input (e.g. Japanese kana) composes correctly.
- [ ] **The window's chrome still works below Terminal Opacity 100, at 80 and at 0, with and without a Theme, with the Sidebar shown and collapsed.** Dragging the title bar over the terminal and over the Sidebar moves the window; double-clicking it zooms; the traffic lights, toolbar buttons, tab chips, split dividers and window edges behave as they do at 100. A drag inside the terminal still selects text and doesn't move the window.
- [ ] The new feature's own behavior (highlight, gesture, etc.) still works.

**Regression:** #0548 passed the old list because the list stopped at the terminal's edge. Test the drag across the title bar's whole height on a real display: only a band of it failed, and the VM didn't reproduce it.
