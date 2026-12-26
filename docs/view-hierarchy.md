# View hierarchy

How Batty's UI is put together. Read this before touching anything in the
terminal / pane / tab / window path. Companion to `Concepts.md` (which
defines the vocabulary) and
[`nsviewrepresentable-state-persistence.md`](nsviewrepresentable-state-persistence.md)
(which justifies the persistent-host pattern). Issues `#0072`, `#0074`,
and `#0075` are the architecture's history.

The view hierarchy is non-trivial because Batty has two intertwined
trees:

1. A **model hierarchy** of value-and-runtime types: Window -> Session ->
   Pane -> Tab -> Terminal Session.
2. An **AppKit/SwiftUI hybrid** that pulls the live terminal `NSView`s
   out of SwiftUI's rebuild churn into a single persistent host.

Anyone touching terminal lifetime, pane composition, or window setup
needs to keep both trees in mind.

---

## 1. The model hierarchy

The canonical containment chain. Defined in `Concepts.md`; this is a
recap with implementation pointers.

```
Window                           (one WindowRuntime per NSWindow)
└── Session                      (one sidebar entry)
    └── SplitTree                (recursive layout)
        ├── Split node           (direction + per-split `SplitRatio` box read only by the divider view, so ratio writes leave `SplitTree.root` unchanged; arranges children)
        └── Pane (leaf)          (one visible region)
            └── Tab (×N)         (one TabRuntime per tab chip)
                └── Terminal Session
                                 (one ghostty_surface_t + PTY)
```

There is no `Workspace` node and no `workspace.json` — layout persistence
was built (`#0030`/`#0031`), then its launch-time read was disabled
(`#0055`), then it was deleted outright (`#0172`, resolved 2026-05-20):
`Workspace.swift`, `WorkspaceConversion.swift`, `WorkspaceManager.swift`,
and `WorkspaceStore.swift` no longer exist in the tree. `#0302`'s pane-kind
proposal (`docs/pane-kinds.md`) designs the Codable `Pane` field as if
persistence lands again, but nothing serializes it today.

Cardinality:

- Many `Window`s, each a `WindowGroup` scene with its own `WindowRuntime`.
- Many `Session`s per Window — ordered, persisted, one selected at a time.
- One `SplitTree` per Session, with a `focusedPaneID`.
- A `SplitTree` is a recursive `enum` of split nodes and pane leaves.
- Many `Tab`s per Pane, with an `activeTabID`.
- Exactly one Terminal Session per Tab. Tab and Terminal Session live
  and die together.

Implementation pointers:

| Model concept | Runtime type | File |
|---|---|---|
| Window | `BattyApp` `Window` scene | [`../Batty/BattyApp.swift`](../Batty/BattyApp.swift) |
| Session | `SessionRuntime` | [`../BattyKit/Sources/BattyKit/SessionRuntime.swift`](../BattyKit/Sources/BattyKit/SessionRuntime.swift) |
| Split tree | `SplitTree` / `SplitTreeNode` | [`../BattyKit/Sources/BattyKit/Model/SplitTree.swift`](../BattyKit/Sources/BattyKit/Model/SplitTree.swift) |
| Pane | `PaneRuntime` | [`../BattyKit/Sources/BattyKit/PaneRuntime.swift`](../BattyKit/Sources/BattyKit/PaneRuntime.swift) |
| Tab | `TabRuntime` | [`../BattyKit/Sources/BattyKit/TabRuntime.swift`](../BattyKit/Sources/BattyKit/TabRuntime.swift) |
| Terminal Session | `TerminalViewState` + `AppTerminalView` | upstream `GhosttyTerminal`; held by `TabRuntime` |

The model layer is `@Observable` reference types (so SwiftUI can react
to mutations without losing identity), wrapping value types
(`SplitDirection`, `Pane`) that stay `Codable` and persistence-ready even
though nothing serializes them today (see the note above the model
hierarchy diagram). Per AGENTS.md's architectural rule, the layout model
stays pure value types either way — view types and libghostty handles
never enter it.

---

## 2. The SwiftUI view tree

What SwiftUI actually renders, top down.

```
BattyApp (Scene)
└── WindowGroup(for: WindowID.self)
    └── ContentView
        └── RootWindowView
            └── NavigationSplitView
                ├── Sidebar column
                │   └── SessionSidebarView
                │       ├── SessionSidebarOutline — an NSOutlineView in an
                │       │   NSViewRepresentable, one NSHostingView cell per Session
                │       │   row (SessionSidebarRow) and Pane row (PaneRow); each row
                │       │   reads its own `session.isSelected`, not the window's
                │       │   selectedSessionID (#0604). Not a SwiftUI List: a List
                │       │   touches every cell on any selection or environment
                │       │   change, so a Session switch scaled with Session count
                │       │   (#0619)
                │       └── .safeAreaInset(.bottom): "+" button (#0065)
                └── Detail column
                    └── SessionDetailView                                ZStack:
                        ├── TerminalHostInstaller                       (NSViewRepresentable;
                        │                                                returns singleton TerminalHostView)
                        ├── ForEach(store.sessions)
                        │   └── SplitContainerView(tree: session.tree)
                        │       │   .opacity(session.id == selected ? 1 : 0)
                        │       └── SplitNodeView (recursive)
                        │           ├── .split node -> HSplit / VSplit
                        │           │   ├── child A: SplitNodeView
                        │           │   └── child B: SplitNodeView
                        │           └── .leaf  node -> PaneView
                        │               └── VStack
                        │                   ├── SlidingTabBar (chips)
                        │                   └── ZStack
                        │                       └── ForEach(pane.tabs)
                        │                           └── TerminalPlaceholderView
                        │                               .allowsHitTesting(activeTab)
                        │                               .opacity(activeTab ? 1 : 0)
                        └── ContentUnavailableView (when no Session)
```

Key files:

- [`../BattyKit/Sources/BattyKit/RootWindowView.swift`](../BattyKit/Sources/BattyKit/RootWindowView.swift)
- [`../BattyKit/Sources/BattyKit/SessionSidebarView.swift`](../BattyKit/Sources/BattyKit/SessionSidebarView.swift)
- [`../BattyKit/Sources/BattyKit/SessionDetailView.swift`](../BattyKit/Sources/BattyKit/SessionDetailView.swift)
- [`../BattyKit/Sources/BattyKit/Views/SplitContainerView.swift`](../BattyKit/Sources/BattyKit/Views/SplitContainerView.swift)
  (contains both `SplitContainerView` and the private recursive `SplitNodeView`)
- [`../BattyKit/Sources/BattyKit/PaneView.swift`](../BattyKit/Sources/BattyKit/PaneView.swift)
- [`../BattyKit/Sources/BattyKit/TerminalPlaceholderView.swift`](../BattyKit/Sources/BattyKit/TerminalPlaceholderView.swift)
- [`../BattyKit/Sources/BattyKit/TerminalHostInstaller.swift`](../BattyKit/Sources/BattyKit/TerminalHostInstaller.swift)

Notes on the layout:

- Non-selected Sessions stay in the tree at `.opacity(0)` and
  `.allowsHitTesting(false)`. They keep their `SplitContainerView`
  mounted so their placeholders keep reporting frames; their terminals
  stay hidden (`isHidden = true`) because the selection action marked
  them not shown (#0605). A frame reported for a Tab that isn't shown is
  only recorded, so mounting alone never sizes, and so never starts, a
  background terminal; see §3 for what does (#0736).
- The placeholder is a `Color.clear` view inside a `GeometryReader`. It
  does **not** host the terminal. It emits geometry through a
  `PreferenceKey` so the host can place the terminal NSView over it.
- No view decides which terminal is shown. The actions that change it
  push it to `TerminalHostStore.setTabShown(_:forTabID:)` synchronously:
  `PaneRuntime.activeTabID`'s observer (Tab switch, add, close),
  `WindowRuntime.selectedSessionID`'s `didSet` (Session switch),
  `hidePane`/`showPane`, and `SplitTree`'s new-Pane adoption. The
  placeholder only reports frames (#0605).
- `RootWindowView.init` is the only view code that can create a runtime,
  through `AppStateStore.runtimeForPresentedWindow`, and keeps the result
  in `@State`. `SessionSidebarView` and `SessionDetailView` receive the
  `WindowRuntime`; `WindowLifecycleNSView` and `WindowDelegate` only look
  one up, with `existingWindowRuntime(for:)`. SwiftUI can rebuild these views
  after `removeWindow`, so a closed id stays closed (`nil`) rather than
  reviving a runtime with a Session in it (#0546).

### See-through windows (#0539)

A content window is non-opaque while `AppStateStore.isWindowSeeThrough` is true: the window isn't in native full screen, and some terminal Pane in any of its Sessions is below full terminal opacity. A Pane's opacity resolves through its own override, its Session's, then the app-wide value. The value is computed, not stored, so it has no writer of its own. `WindowSeeThroughScope`, which wraps the `NavigationSplitView` in `RootWindowView`, is its only reader in views and hands it to `WindowChromeApplier` and to `\.windowIsSeeThrough`, so a structural change in any Session re-evaluates only that scope, not `RootWindowView.body` (#0608). It sits inside `WindowChromeScope`, the only view that derives the window's chrome (`AppStateStore.themeChrome(for:)`), and takes the palette it hands to `WindowChromeApplier` from `\.themeChrome` (#0612). `WindowSeeThrough.apply` is the only writer of `isOpaque` and `backgroundColor`, writes only the properties that differ, and runs in the applier's deferred hop, never inside the layout pass. The fills sit in `.background`s below or beside the surface, and the terminal host's position doesn't change.

### A Session's picture behind its Panes (#1240)

A Session's background image, which is also where a Project's arrives, is drawn once: `SessionBackdrop`, the innermost `.background` of `SessionDetailView`'s `ZStack`, behind the terminal host and in front of the backdrop fill. It follows the selected Session and fills the area that holds the Panes, not the Sidebar or title bar. `SpanningPictureView` is a plain `NSView` whose `hitTest` is `nil`, that registers no drag types and takes no focus, so it doesn't change §4's rules for clicks and drops.

- **The picture's layer carries the Theme's color too** (`SpanningBackground`). The terminals over it are clear (`background-opacity = 0`, no `background-image`), so one without a frame yet looks the same as one with a frame. A terminal paints a background only while a program has set its color (OSC 11), or when the user lets programs' own backgrounds fade.
- **Surfaces can be clear in an opaque window.** `isWindowSeeThrough` reads the settings, never the surfaces.
- **Terminals are solid until the picture is decoded**, and stay solid if its file is missing or broken. `SessionRuntime` owns that order: `updateSpanningPicture()` runs from the override's setters, decodes off the main thread and then tells its Tabs. The decoded copy lives as long as a Session has the image, so a Session switch decodes nothing.
- **View Panes paint a fill over it** (`ViewPaneFill`, #1241), at least `SpanningBackground.minimumViewCover` of their own color with what the layer already has. Their header stays solid. Without a picture, or with Reduce Transparency on, the fill is solid, also in a see-through Window (#0334). `\.viewShowsPicture` tells a view to leave out solid backgrounds of its own.
- **A Tab's or Pane's own image, and the one in Settings,** are still drawn by libghostty in each terminal.

A press on the title strip's empty views doesn't drag a non-opaque window on macOS 27.0, for a reason not known, though it does reach the app (#0548). So `TerminalClickFocusMonitor` calls `performDrag(with:)` for those presses, by an exact class name allowlist in `TitleStripDrag`. Opaque windows don't take this path.

---

## 3. The terminal host architecture

The load-bearing section. After `#0072` -> `#0074` -> `#0075` Phase 2,
the terminal NSViews live outside SwiftUI's rebuild path entirely.
`#0236` extended the design to support one host per content window
(see amendments in §§4–6 below and `docs/multi-window-design.md` §3).

```
              SwiftUI                                AppKit
              -------                                ------

         TerminalHostInstaller(windowID: W)
         (NSViewRepresentable)  ------\
                                       \
                                        \
                                         v
                                  TerminalHostStore.shared       (singleton, @MainActor)
                                  --------------------------
                                   .hosts :                             |
                                       [WindowID: TerminalHostView]    | one host per
                                   .terminalViews :                    | content window
                                       [UUID: AppTerminalView]         |
                                   .tabWindowMap :                     | strong ref
                                       [UUID: WindowID]                | from store
                                                                       |
        TerminalPlaceholderView                                        |
        (per-tab; geometry probe)                                      |
            onGeometryChange (frames only; may reveal, never hides)    |
              -> TerminalHostStore.shared.reportFrame(_:forTabID:)     |
        Actions (Tab / Session / Pane visibility)                      |
              -> TerminalHostStore.shared.setTabShown(_:forTabID:)     |
                                                                       |
                                                                       v
                                                   TerminalHostView (NSView, isFlipped=true)
                                                   — one per content window —
                                                   subviews (one per live TabRuntime in window):
                                                      AppTerminalView (#tab-A) frame, isHidden
                                                      AppTerminalView (#tab-B) frame, isHidden
                                                      AppTerminalView (#tab-C) frame, isHidden
                                                      ...
```

Why this exists. SwiftUI tears down `NSViewRepresentable` hosts on
rebuild — a sidebar collapse, a session selection change, a window
resize that crosses a layout threshold, *anything* can cause the
representable to be dismantled and re-made. Pre-`#0075`, hosting the
`AppTerminalView` directly inside a per-pane `NSViewRepresentable`
meant SwiftUI could (and did) destroy the underlying `ghostty_surface_t`
and kill the shell. The persistent-host design moves ownership of the
`AppTerminalView` from the representable to the store:

- `TerminalHostStore.shared` lives for the lifetime of the process.
- `TerminalHostStore.shared.hostView(forWindowID:)` lazily creates and
  permanently owns one `TerminalHostView` per content `WindowID`.
- `TerminalHostInstaller.makeNSView(context:)` returns that **same
  instance** for the window every call. SwiftUI is free to dismantle and
  remake the representable; the host and every terminal subview survive
  in the store. This is Pattern 3 from
  [`nsviewrepresentable-state-persistence.md`](nsviewrepresentable-state-persistence.md).
- Each `TabRuntime` gets its `AppTerminalView` created lazily in
  `TerminalHostStore.terminalView(for:windowID:)`, added to **that
  window's host** once, and **never reparented** — not even to another
  window's host (amendment 1 in §4 below).
- libghostty creates the surface (PTY, shell, any `--command`) only once
  the view has a window **and** a non-zero size. The view is created at
  `.zero` and only a shown Tab's `reportFrame` gives it a frame, so a
  Tab that isn't shown would not start until it was first shown (#0736).
  So the actions that create a Tab (`SplitTree`'s splits and
  `PaneRuntime.addTab`, through `SplitTree.terminalStarter`, which
  `WindowRuntime` wires for every Session it holds) call
  `TerminalHostStore.startTerminal(for:windowID:seed:)`. It creates the
  view and gives a never-sized one a **seed size**: half the split
  source's recorded frame, a sibling Tab's, the host's bounds, or a fixed
  fallback. It records no frame and reveals nothing, so a shown Tab is
  still revealed at its placeholder's first frame and a Tab that isn't
  shown keeps the seed size until it is shown. When the window's host is
  not in a window yet (launch, windowless tests) it does nothing and the
  placeholder creates the view, as the fallback creator.
- A Tab's signals (its end, its folder, its alerts) are connected to the
  app in the same actions, before the terminal starts, not in a view: a
  hidden Pane has none (#1151). `SplitTree.terminalWirer` and
  `WindowRuntime.tabSignalWirer` lead to
  `AppStateStore.wireTerminalSignals(for:)`. A Session that joins a Window
  (new, restored, a Project's) has the Tabs it brings connected then. The
  clipboard question stays with `PaneView`, so a program in a Pane nobody
  has seen brings up no question.
- `TerminalPlaceholderView` reads its `windowID` from the SwiftUI
  environment (set by `SessionDetailView`) and passes it to
  `terminalView(for:windowID:)`. Geometry reporting goes directly to
  `TerminalHostStore.reportFrame(_:forTabID:)` via `onGeometryChange`.
- A view is shown when its Tab is marked shown **and** its placeholder
  has reported a frame. `setTabShown(_:forTabID:)` is called only by the
  actions, outside layout; it hides a view, resigning it as first
  responder first, and reveals one whose frame is already known.
  `reportFrame(_:forTabID:)` runs inside layout; it moves a shown Tab's
  view and reveals it on its first frame, and never hides (#0605).
  `updatePlacements(_:forWindowID:)` is a per-window reconcile, kept
  for tests, scoped so one window's placements cannot affect another
  window's terminals (amendment 4 in §4).
- Each report carries the `SplitTree.arrangement` its placeholder was
  made with (`ArrangedFrame`, #1319). SwiftUI lays the views of the
  previous arrangement out once more, and keeps them while a change is
  animated: they go on reporting, and a quick change back revives them
  with a frame they have reported before, so they would say nothing. The number goes up with each write of
  `SplitTree.root` and in `hidePane` and `showPane`, only in actions. A new
  number makes every live placeholder report again; the store and
  `PaneFrameTracker` ignore an earlier number than the last. A frame that
  didn't change writes nothing to the terminal's view. `SplitContainerView`
  reads the number once and hands it down as a parameter. Never read it
  further down or put it in the environment: a leaving view would take the
  new number.
- An observer remote Tab (#0845) draws at the controller's grid, not
  its Pane's. Its view's frame is the grid's frame, centred inside the
  rect its placeholder reports and clamped to it, while `frames[id]`
  stays that rect. `RemoteTabModel.observedGrid` reaches
  `setObservedGrid(_:forTabID:)` and the surface's published metrics
  reach `surfaceMetricsChanged(_:forTabID:)`, both from events; only
  those two change the observer's font (Scale to Fit), never
  `reportFrame`. A layer border draws the hairline, so no subview or
  overlay is added. The margin around the grid needs no fill:
  `SessionDetailView`'s backdrop, behind the host, shows through it. A
  fill in `PaneView` covers the terminal instead (#1313).
- The store records every released tab id and refuses to create a view
  or record a frame or shown state for it again. SwiftUI can evaluate a closing
  Pane's placeholder `body` after the close, and without that refusal it
  re-creates a view (and PTY) that nothing ever hides or releases (#0535).

This mirrors the **Surface registry** rule in AGENTS.md: SwiftUI only
ever stores `surfaceID: UUID`, never the C handle; view rebuilds must
not destroy surfaces. Here the same idea is one level up — SwiftUI
stores at most `tab.id`, the host store maps `tab.id` to the live
`AppTerminalView`, and view rebuilds can't touch the NSView.

Key files:

- [`../BattyKit/Sources/BattyKit/Runtime/TerminalHostStore.swift`](../BattyKit/Sources/BattyKit/Runtime/TerminalHostStore.swift)
  — the process-wide host registry; placement mutators are window-scoped.
- [`../BattyKit/Sources/BattyKit/Views/TerminalHostView.swift`](../BattyKit/Sources/BattyKit/Views/TerminalHostView.swift)
  — the persistent container `NSView` (`isFlipped = true` to match
  SwiftUI coordinates).
- [`../BattyKit/Sources/BattyKit/Util/TerminalHostInstaller.swift`](../BattyKit/Sources/BattyKit/Util/TerminalHostInstaller.swift)
  — the `NSViewRepresentable` shim. `makeNSView` returns the per-window
  host; `updateNSView` and `dismantleNSView` are no-ops by design.
- [`../BattyKit/Sources/BattyKit/Views/TerminalPlaceholderView.swift`](../BattyKit/Sources/BattyKit/Views/TerminalPlaceholderView.swift)
  — the geometry probe that reports per-tab frames (never visibility).

---

## 4. Rules of the road for anyone touching the terminal path

These are non-negotiable. Violating any one of them re-introduces the
class of bugs `#0072`/`#0074`/`#0075` were filed to eliminate.
Amendments 1–4 were added in `#0236` to extend the rules to a
multi-window topology; they do not change single-window behavior.

- **Never call `removeFromSuperview()` on an `AppTerminalView` outside
  the tab-close path.** The only legitimate caller is
  `TerminalHostStore.releaseTerminalView(forTabID:)`, which is invoked
  from `AppStateStore.closeTab(id:)` (for per-tab close) and from the
  window-close cascade (routing through the same per-tab close path for
  every tab in the closing window). If you find yourself reaching for
  `removeFromSuperview()` elsewhere, you are wrong.

- **Never replace the host's `subviews` array.** Treat `host.subviews`
  as append-only-and-individually-removable. Wholesale replacement
  destroys every live PTY.

- **Never recreate a tab's `AppTerminalView` while the `TabRuntime` is
  alive.** `TerminalHostStore.terminalView(for:windowID:)` is idempotent:
  it returns the existing view on every call after the first, and
  returns `nil` (creating nothing) for a tab id already passed to
  `releaseTerminalView(forTabID:)` (#0535). If you
  bypass it to build a fresh `AppTerminalView`, the old one stays in
  the host, the new one isn't tracked, and bell/title/focus events
  scatter.

- **`updateNSView` is a no-op (or property mutation only).** The
  `TerminalHostInstaller` ships an explicitly empty `updateNSView`. Do
  not add `addSubview`/`removeFromSuperview` to it. Geometry flows
  through `TerminalHostStore.reportFrame(_:forTabID:)` and visibility
  through `setTabShown(_:forTabID:)`, not through representable updates.

- **The placeholder is empty by design.** Don't put SwiftUI content
  inside `TerminalPlaceholderView`. Pane overlays (bell flash, focus
  border) live in `PaneView`, not the placeholder.

- **Everything a `PaneView` draws is over the terminal, its
  `.background` too.** `TerminalHostInstaller` is the first child of
  `SessionDetailView`'s `ZStack`, so the host is behind every
  `SplitContainerView`. An opaque fill anywhere in the terminal
  rectangle of a `PaneView`, the placeholder or a split hides the
  terminal, while its text still reads correctly from the surface: a
  Theme fill behind the placeholder made every observing Tab blank
  (#1313). What must be behind the terminals goes in the `.background`
  of `SessionDetailView`'s `ZStack`. `TerminalCoverPictureTests` checks
  the pixels of ordinary Tabs, `ObserverPictureTests` those of a remote
  one.

- **AppKit-on-top means AppKit owns AppKit-level event registration.**
  AppKit's drag-and-drop dispatch (and any other registration-keyed
  event path) walks the deepest NSView at the cursor whose
  `registerForDraggedTypes` includes a matching type. It does **not**
  fall through to a SwiftUI sibling underneath an opaque AppKit
  subview — `hitTest` and drag dispatch use different paths. The
  SwiftUI placeholder is clear and registers for nothing, so the host
  and its `AppTerminalView` subviews get these events although SwiftUI
  draws them first, and anything that goes through AppKit registration
  (drops, services menu, drag sources, etc.) must be registered on
  `TerminalHostView` itself, not on a SwiftUI `.onDrop` modifier on
  the placeholder. The fix for `#0102` adds `registerForDraggedTypes`
  and the `draggingEntered/performDragOperation` overrides to
  `TerminalHostView` for the file-drop path; future event paths with
  the same shape go in the same place.

**Amendment 1 (`#0236`) — cross-window reparenting is forbidden.**
An `AppTerminalView` is added to exactly one window's `TerminalHostView`
and never moves to another host. The §5 invariant is per-window: once
`view.window` is set to a content `NSWindow`, it stays that window for
the entire lifetime of the `AppTerminalView`. Moving a session between
windows would require reparenting the `AppTerminalView` across hosts,
which is forbidden; see `docs/multi-window-design.md` §10 (out of
scope for v1). `TerminalHostStore.terminalView(for:windowID:)` logs an
error and returns the existing view if called with a mismatched
`windowID` for a tab that's already registered.

**Amendment 2 (`#0236`) — window close routes through the per-tab
close path.**
`releaseTerminalView(forTabID:)` remains the **sole** `removeFromSuperview`
caller. Window close calls `closeTab(id:)` (or its cascade) for every
tab in the window, which invokes `releaseTerminalView`. After all tabs
are released, `releaseHost(forWindowID:)` drops the host entry from the
registry. A host is never torn down while it still contains terminal
subviews — `releaseHost` logs a warning and is a no-op if orphaned
tab entries remain.

**Amendment 3 (`#0236`) — per-window placement maps guard cross-window
churn.**
`updatePlacements(_:forWindowID:)` touches only the terminal views whose
`tabWindowMap[tabID] == windowID`. One window's preference emissions
(from its `TerminalPlaceholderView` subtree) can never hide or resize
another window's terminals.

**Amendment 4 (`#0236`) — window close must not disturb surviving
windows' terminal state.**
When a window closes, its SwiftUI tree unmounts, which may trigger
`onPreferenceChange` or `onGeometryChange` callbacks. These must only
emit into that window's placement scope. The per-window placement
isolation (Amendment 3) is the guard: surviving windows' terminals
are unaffected because the closing window's callbacks are scoped to its
own `windowID`.

These restate the rules from
[`nsviewrepresentable-state-persistence.md`](nsviewrepresentable-state-persistence.md)
in Batty's specific terminology.

---

## 5. Lifecycle of a terminal NSView

A timeline from `TabRuntime.init` through tab close (single window;
multi-window is identical per window, with the `windowID` scoping at
each step).

```
  time
   |
   |  TabRuntime.init
   |    creates TerminalViewState (libghostty model)
   |    terminalNSView = nil
   |    [no AppTerminalView yet; no PTY yet]
   |
   |  The view is created by whichever comes first:
   |    (a) the action that created the Tab (split, addTab), when the
   |        window's host is on screen:
   |        TerminalHostStore.startTerminal(for:windowID:seed:)
   |    (b) the first mount of TerminalPlaceholderView for this tab, which
   |        reads windowID from the SwiftUI environment (set by
   |        SessionDetailView) and calls terminalView(for:windowID:) from body
   |    either way the store lazily creates the AppTerminalView at .zero,
   |    sets isHidden = true, calls hostView(forWindowID:).addSubview(view),
   |    records terminalViews[tab.id] and tabWindowMap[tab.id], and sets
   |    tab.terminalNSView = view
   |    log: "created terminal view for tab <UUID> in window <UUID>"
   |    viewDidMoveToWindow fires, but a .zero view has no surface yet
   |    (libghostty: "surface rebuild skipped: invalid view size")
   |
   |  A restored remote Tab doesn't wait for a view: once the paired
   |  servers have loaded, its RemoteTerminalBridge listens (#1253). It
   |  attaches without a size, four Tabs at a time for each server
   |  (RemoteListenQueue), reads the output for bells and modes, and gives
   |  nothing to the surface's session. At the first size below, a Tab in
   |  control keeps that stream, so an open question isn't withdrawn. A
   |  second, observing stream fetches the history, the two are joined by
   |  output offset (RemoteShowing), and then the size is sent. Any other
   |  Tab, or a doubt about the join, opens a new stream that draws
   |  everything.
   |
   |  Tabs of a running Project (projectRuns, #1132) are restored in the
   |  same way. When the server then answers the Remote Terminals list,
   |  AppStateStore+RunRestore compares the Session with it, and can add a
   |  Tab for a terminal that was made elsewhere: PaneRuntime.addRemoteTab
   |  with select: false, last in the first visible terminal Pane. It moves
   |  no focus and makes no Pane, runs from the registry's completion and
   |  never from a view, and its Tab listens like any other unshown one.
   |
   |  A restored local Tab whose program runs in BattyHost listens too
   |  (#1156): HostRestoreCoordinator lets two at a time attach without a
   |  size, those on screen last. HostTerminalBridge reads the output for
   |  bells and throws it away; there is no surface. At the first size it
   |  attaches again on the same connection, and the helper sends everything
   |  it kept. Output that comes before that snapshot is in it, so it is
   |  only listened to.
   |
   |  The view gets its first non-zero size, from whichever comes first:
   |    (a) startTerminal's seed size (setFrameSize), in the same action
   |        log: "started terminal for tab <UUID> in window <UUID> seed=WxH shown=<bool>"
   |    (b) the placeholder's first reportFrame for a shown Tab, or
   |        setTabShown(true) once a frame is recorded; a Tab that isn't
   |        shown and wasn't started by an action waits for this
   |    libghostty sees a window and a valid size and creates the surface:
   |    PTY spawns, IO/render threads start, display link binds
   |    log (libghostty): "surface rebuild succeeded", "io_exec: started subcommand"
   |    log: "attached host to window"  (first mount for this window only)
   |
   |  Selection actions (Tab / Session switch, hide / show Pane, split)
   |    -> TerminalHostStore.setTabShown(_:forTabID:), outside layout
   |    store hides the outgoing view (resigning first responder) and
   |    reveals the incoming one if its frame is known
   |
   |  Subsequent SwiftUI activity (selection, splits, sidebar toggle,
   |  pane focus change, window resize, NSViewRepresentable churn)
   |    placeholder's onGeometryChange
   |      -> TerminalHostStore.reportFrame(_:forTabID:)
   |    store mutates view.frame, and reveals a shown Tab's view on its
   |    first frame; it never hides from here
   |    viewDidMoveToWindow does NOT fire again
   |    PTY untouched, scrollback untouched, selection untouched
   |
   |  WindowRuntime.closeTab(id:)  [or PaneRuntime.closeOtherTabs /
   |  closePane / removeSession / the window-close cascade — every
   |  close path calls releaseTerminalView directly, making it the
   |  single choke point for surface teardown regardless of entry
   |  point, #0289]
   |    TerminalHostStore.releaseTerminalView(forTabID:)
   |      terminalViews.removeValue(forKey: id)
   |      shownTabIDs / frames entries removed (before the guard, so a
   |      Tab that never got a view leaves none either)
   |      tabWindowMap.removeValue(forKey: id)
   |      view.controller = nil   (#0289 — see note below)
   |        TerminalSurfaceCoordinator.controller's didSet fires
   |        synchronously -> rebuildIfReady(removingBridgeFrom: old) ->
   |        tearDownSurface -> surface?.free() -> ghostty_surface_free
   |        PTY killed, Metal resources released, retainedBridges balanced
   |        (guarded by TerminalSurface.hasBeenFreed — safe even if no
   |        surface existed yet)
   |      view.removeFromSuperview()
   |        viewDidMoveToWindow(nil) fires synchronously inside libghostty
   |        (stops the display link, drops focus — surface is already
   |        gone by this point)
   |      tab.terminalNSView = nil   (reference hygiene, not a free —
   |        see note below)
   |    log: "released terminal view for tab <UUID>: surface and PTY
   |    freed synchronously"   <- trustworthy: the free above already
   |    happened, synchronously, before this line runs
   |    [half a second later, purely diagnostic — nothing gates on this]
   |      IF something still references the AppTerminalView:
   |        log (debug): "AppTerminalView ... still referenced ..."
   |        (reference hygiene only; the surface is already freed)
   |      IF something still references the TabRuntime:
   |        log (notice): "TabRuntime ... still referenced ..."
   |        (expected transient — SwiftUI can hold a just-closed tab's
   |        TabRuntime for a render pass or two; only sustained/repeated
   |        notices across unrelated closes indicate a real problem)
   |        this is the one that matters for the ghostty APP, not the
   |        surface: TabRuntime.terminal.controller is a second,
   |        independent strong reference to the same TerminalController,
   |        and TerminalController.deinit -> ghostty_app_free only runs
   |        once TabRuntime itself deallocates — unaffected by anything
   |        above, same as before #0289
   |
   |  [Window close only] — after ALL tabs in the window released:
   |    TerminalHostStore.releaseHost(forWindowID:)
   |    hosts.removeValue(forKey: windowID)
   |    log: "released host for window <UUID>"
   |
   v
```

The invariant: between steps 2 and 5, `view.window` is the same
NSWindow for the entire lifetime of the `AppTerminalView`. This is a
per-window invariant: no reparenting across hosts is permitted
(Amendment 1 in §4).

**#0289 correction.** Earlier versions of this document (and of
`releaseTerminalView` itself) treated "released terminal view" as
evidence the surface was freed. It wasn't: that log used to fire as
soon as Batty's own references were dropped, before `AppTerminalView`
necessarily deallocated — and `TerminalSurfaceCoordinator`, which owns
`ghostty_surface_free`, is `internal` to `GhosttyTerminal`, so it looked
like Batty had no way to force that call directly. It does, though:
`AppTerminalView.controller` — the property this store already uses to
attach a view to its tab's `TerminalController` — is `open`, and its
setter forwards to the coordinator's `controller`, whose `didSet` tears
the surface down *before* checking whether the new value is non-nil.
`releaseTerminalView` now sets it to `nil` as part of the close path,
which makes the free genuinely synchronous and deterministic — the
issue's actual ask — rather than a proxy or a wait-and-see log one turn
later. "released terminal view" is now trustworthy for the surface and
PTY specifically, because the free it reports already happened by the
time it's logged.

**What this still doesn't cover: the ghostty app.** `TabRuntime.terminal`
(a `TerminalViewState`) holds its own independent strong reference to
the same `TerminalController` — a second retainer alongside the view's,
not removed by anything above. `TerminalController.deinit` is what
calls `ghostty_app_free`, gated on `TabRuntime` itself deallocating.
Batty creates one `ghostty_app_t` per Tab, owning its own glyph-atlas
cache (`issues/0285/investigation-source.md` — the leading explanation
for the umbrella's IOAccelerator figure), so a SwiftUI reference that
outlives a tab's close (`TerminalPlaceholderView.tab`, a stuck rename
sheet) still defers that free exactly as it always has — #0289 doesn't
change this, and doesn't claim to; #0287 is where a shared-controller
design would close the gap. `tab.terminalNSView = nil` is reference
hygiene (no stale reads of a torn-down view through `TabRuntime`), not
what frees anything — the surface free above happens through the
view's own `controller` property regardless of whether `TabRuntime` is
still around.

---

## 6. Common debugging signals

When something looks wrong, check the log stream in Console.app with
`subsystem == co.sstools.Batty` and these categories. Each line below
is what *normal* looks like.

| Signal | Category | What "good" looks like |
|---|---|---|
| `created terminal view for tab <UUID> in window <UUID>` | `TerminalHostStore` | Fires **exactly once per tab**, from the action that created it or at first appearance. |
| `started terminal for tab <UUID> in window <UUID> seed=WxH shown=<bool>` | `TerminalHostStore` | Fires once per Tab a split or `addTab` created while its window's host was on screen, in that action, followed by libghostty's `surface rebuild succeeded`. Missing for such a Tab means its terminal waits for its first reveal (#0736). |
| `released terminal view for tab <UUID>: surface and PTY freed synchronously` | `TerminalHostStore` | Fires **exactly once per closed tab**, from `releaseTerminalView(forTabID:)` — the single choke point every close path funnels through. **This is now trustworthy for the surface and PTY** (#0289): by the time this logs, `view.controller = nil` has already run `ghostty_surface_free` synchronously. It does **not** confirm the ghostty app was freed — that's a separate, independent chain; see the two diagnostic signals below. |
| `AppTerminalView for tab <UUID> still referenced 0.5s after release` (debug) | `TerminalHostStore` | Diagnostic only, not a teardown problem — the surface and PTY are already gone by the time this could fire. Persistent occurrences across many tabs might be worth a look at reference hygiene, but nothing depends on this clearing. |
| `TabRuntime for tab <UUID> still referenced 0.5s after release` (notice) | `TerminalHostStore` | **A transient, occasional hit is expected**, not a bug — SwiftUI can hold a just-closed tab's `TabRuntime` alive for a render pass or two. This is the signal for the ghostty app (`ghostty_app_t` + its glyph atlas, #0285), which frees only when `TabRuntime` deallocates — independent of the surface, which is already gone. **Repeated notices across multiple, unrelated tab closes** — not one — is the actual leak signal: something is holding a `TabRuntime` reference past its tab's close. |
| `created host for window <UUID>` | `TerminalHostStore` | Fires **once per content window**, when that window's host is first requested. |
| `released host for window <UUID>` | `TerminalHostStore` | Fires **once per content window close**, after all the window's tabs have been released. |
| `attached host to window` | `TerminalHostView` | Fires **once per content window**, when that window's host first lands in the window. More than once **for the same window** means the host is being recreated — the persistence is broken. |
| libghostty `io_exec: started subcommand` | (libghostty internal) | Fires **only on tab create**. Firing during navigation, selection, or resize means a PTY is being respawned — the persistence is broken. |
| `focus skipped: no AppTerminalView matched the requested terminal state` | various | **A brief one at cold launch is expected** (focus runs before the first placeholder mount). Persistent or repeated ones during navigation mean the host attach is broken. |

Quick diagnostic playbook:

- **Terminal is blank after switching session.** The placeholder is
  reporting frames but the host isn't applying them. Check
  `TerminalHostStore.reportFrame(_:forTabID:)` is being called from
  `TerminalPlaceholderView.onGeometryChange`, and that the action that
  made the Tab visible called `setTabShown(true, …)` for the active tab
  (`isTabShown`).
- **Terminal reappears empty after the sidebar collapse.** The
  representable was torn down and `makeNSView` built a *new* host
  instead of returning the window's existing one. Verify
  `TerminalHostInstaller.makeNSView` returns
  `TerminalHostStore.shared.hostView(forWindowID: windowID)` (not a
  freshly constructed `TerminalHostView(frame: .zero)`).
- **Multiple shell prompts appear when opening a tab.** `terminalView(for:windowID:)`
  was bypassed and a fresh `AppTerminalView` was constructed. The new view
  spawns a new PTY; the old one is still attached. Always go through the
  store.
- **Click in a terminal doesn't focus it / clicks pass through the
  terminal area.** Hit-testing on `TerminalHostView` is custom (see the
  file); a `frame` mismatch between the placeholder and the host's
  subview makes the click miss. Log the `reportFrame` calls and the
  host subview's `frame` for the same tab id and compare.
- **PTY survives after the tab chip is gone.** The PTY belongs to the
  *surface*, not the ghostty app — `ghostty_surface_free` is what kills
  it, and since #0289 that happens synchronously inside
  `releaseTerminalView(forTabID:)` (via `view.controller = nil`), before
  the "released terminal view" log even fires. So first check whether
  `releaseTerminalView(forTabID:)` ran at all (the close path in
  `WindowRuntime` should call it, directly or via `PaneRuntime
  .removeTab` / `.closeOtherTabs`) — if that log is missing, the close
  path didn't reach the store. If it *is* present, the PTY should
  already be dead; a still-running process at that point points
  somewhere other than this teardown path (a second surface for the
  same shell, a process the PTY spawned that outlived it, etc.), not at
  a lingering `TabRuntime` — that only defers the ghostty *app* and its
  glyph atlas, not the PTY.
- **`releaseHost` logs a warning and the host stays.** A tab's
  `releaseTerminalView` wasn't called before `releaseHost`. The window-
  close path must iterate all tabs in the window's sessions and close
  each one before calling `releaseHost`.

---

## Quick answer key for new contributors

- *Where does a tab's NSView live?* — Inside the `TerminalHostView` for
  its window (`TerminalHostStore.shared.hostView(forWindowID: tab's window)`),
  as one of its `subviews`. Created lazily via
  `TerminalHostStore.terminalView(for:windowID:)`. Released by
  `TerminalHostStore.releaseTerminalView(forTabID:)` on `closeTab`.
- *What happens when SwiftUI tears down a `PaneView`?* — Nothing
  destructive to the terminal. The placeholder stops reporting frames;
  the action that removed the Pane from view (`hidePane`) already marked
  its Tabs not shown, which hid their views; the `AppTerminalView`
  remains in the host, attached to the window, with its PTY running. If
  the pane re-appears, `showPane` marks its active Tab shown, the
  placeholder mounts again, and its first frame report re-shows the view
  at the new frame.
- *Where do I look if the terminal is blank?* — Three places, in order:
  (1) is `TerminalHostInstaller` returning the same host for this window
  (not a fresh one)? (2) is the Tab shown (`isTabShown`) and has the
  placeholder reported a frame (`reportedFrame(forTabID:)`)? (3) is the
  host's matching subview unhidden and at the reported frame?

---

*Document version: 4 — 2026-08-01. §§3–6 amended in #0236 for
per-window host topology (one TerminalHostView per content window).
§§5–6 corrected in #0289: `releaseTerminalView(forTabID:)` now forces
`ghostty_surface_free` synchronously via `view.controller = nil`
(`AppTerminalView.controller` is `open`, even though the coordinator
that owns the C call is not), so "released terminal view" is
trustworthy evidence the surface and PTY are gone by the time it logs.
The ghostty app is a separate, still-ARC-deferred chain — gated on
`TabRuntime` deallocating, since `TabRuntime.terminal.controller` holds
its own independent reference to the same `TerminalController` — with
its own diagnostic-only, transient-expected notice. §1 corrected in
#0302: removed the stale `Workspace` root node and `WorkspaceManager.swift`
table row — that source was deleted by #0172 (2026-05-20), before this
document's version-4 revision date, and the reference should have been
scrubbed then; see `docs/pane-kinds.md` §4 for the full history and for
the pane-kind design that (re-)introduces a persistence-ready `Pane.kind`
field without reviving `workspace.json`.*
