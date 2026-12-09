# Feature flags

Unfinished features land on `main` behind a flag until the release that ships them (`AGENTS.md`, "Release branches"). With the flag off a feature is invisible and inert: no menu, Command Palette, Sidebar or CLI entry points, and no reads or writes of the feature's files.

The flags that exist today are listed under "Current flags". This page is also the recipe for the next one.

## Policy

**On in Batty Beta, off in Prod**, derived from the variant alone. There is no `UserDefaults` switch and no way to enable a flag in Prod.

## How to add a flag

Add a `FeatureFlags` struct (one `Bool` per flag) in `BattyKit/Sources/BattyXPCCore/`, because both `BattyKit` and the `batty` CLI link that target. Give it two resolution paths:

- **App and BattyKit (runtime).** A `resolved(bundleIdentifier:)` that maps `Bundle.main.bundleIdentifier` through `ServiceNames.Variant`. A nil or unknown identifier fails closed to off and logs an error. `AppStateStore.init` takes a `featureFlags:` parameter (default `.resolved()`) and stores it as `store.featureFlags`. Views, commands, the palette and XPC handlers read `store.featureFlags`. Unit tests pass an explicit value.
- **CLI (compile time).** The `batty` binary has no `Info.plist`, so a `current` property derives the value from `ServiceNames.current` (set by `-DBATTY_VARIANT_BETA` in the "Embed CLI" build phase). Under `swift test` it is always off, so code that branches on it takes the flag as a parameter and tests exercise both branches.

UI tests run against the Beta bundle, so a flag is on there. To prove flag-off inertness, add an environment override (an `environment:` parameter on `resolved`) that is read only when the UI-test driver variable `BATTY_UI_TEST_SCRIPT` is present and that can only force a flag off, never on.

Record each gate site (file, symbol, what the flag changes) as you add it, so removing the flag is "delete the property, fix the compile errors, check the list". Delete the flag in the release that ships the feature, along with its flag-off tests.

## Current flags

`FeatureFlags` is in `BattyKit/Sources/BattyXPCCore/FeatureFlags.swift`.

- `sharedProjectImages` (#0551): a Shared Project's background image is copied through an iCloud Drive folder. The CLI never reads it (`FeatureFlags.current` sets it only because the initializer needs every flag), and no UI-test override because a UI-test build has no entitlement and so has no transport. Remove it in the release that ships the feature, after the user has run U1 to U8 in `issues/0551.md`. Gate sites:
  - `AppStateStore.defaultSharedImageTransport`: no transport, so no shared folder is read or written, unless the flag is on.
  - `ProjectStore.sharedImagesEnabled`: true only with a transport. False keeps records, merges and `projects.json` as they were.
  - `BattyKit/Sources/BattyKit/Help/10-projects.md` keeps "choose the image on each Mac" until the flag goes, because Help ships in Prod. Update that sentence when removing the flag.

- `ptyHost` (#0696, on `main` since 2026-11-30 (user decision, #0726 A); remove it in the release that ships the feature (#0726 E)): Tabs run on an `.inMemory` libghostty surface fed by a PTY Batty owns whose PTY and shell live in the BattyHost helper (a per-user LaunchAgent); an in-process PTY is used only when the helper can't be reached, and by the `co.sstools.Batty.hostInProcessPTY` debug default. Needs **both** the flag and the user's opt-in, `SettingsPreference.keepTerminalsRunningKey` (off by default, turned on in Settings › Advanced › Terminals). UI-test force-off override: `BATTY_UI_TEST_FORCE_PTY_HOST_OFF=1` with `BATTY_UI_TEST_SCRIPT` set. Gate sites:
  - `SettingsPreference.ptyHostEnabled(flags:defaults:)`: the single gate, flag and opt-in.
  - `HostBridgeFactory.live` (`Runtime/HostTerminal/HostBridgeFactory.swift`, built by `gated(flags:defaults:client:)`): returns no bridge unless the gate is on, so `TabRuntime` keeps the `.exec` backend and nothing else about the host path runs.
  - `HostTerminalLifecycle.connectIfEnabled` (launch, `Batty/BattyApp.swift`): the only launch-time contact with BattyHost; with the gate off nothing looks up the Mach service, so launchd never starts the helper.
  - `AdvancedSettingsView` shows the "Terminals" section (`HostTerminalSettings`) only when `HostSettingsModel.sectionVisible(flags:)` (the flag alone; the toggle inside is the opt-in). `HostAgentController.register()` runs only from that toggle (#0674).
  - `AppStateStore.shared` (`HostSessionPersistence.launchSnapshot(gateOn:)`): the terminal layout snapshot (`terminal-layout.json` in the variant's Application Support folder) is read at launch only with the gate on; `HostSessionPersistence.persist` writes it only with the gate on (`HostSessionPersistence.shared`'s gate closure). With the gate off the seeded window is built as before and the file is never touched.
  - `AppStateStore.restoreReminders` (#0808): pending Reminders come back only from the snapshot, so only with the gate on. The quit alert counts `pendingRemindersNotRestored` instead of every pending Reminder only with the gate on. `BattyKit/Sources/BattyKit/Help/06-notifications.md` keeps "A Reminder still notifies after you quit Batty, but that notification only offers Open Session." until the flag goes, because Help ships in Prod. When removing the flag, add that with Keep terminals running on the Reminder also comes back with its Session.
  - `HostRestart.isAvailable(flags:optIn:)` (`BattyCommands`, File menu): File › Restart exists only with the flag and the opt-in.
  - `HostRestart.prepareForQuit` and `HostRestart.lastWindowWillClose` (app delegate, `WindowDelegate.windowWillClose`): with the gate off, `prepareForQuit` only marks termination (inert without a host bridge) and `lastWindowWillClose` does nothing; the snapshot write, the helper flush and the relauncher need the gate.
  - `HostQuitGuard.setOptIn` (`HostTerminalLifecycle.connectIfEnabled` after its gate check, and the Settings toggle in `HostSettingsModel.setEnabled`): holds off sudden and automatic termination while the opt-in is on, so `terminate:` reaches `applicationShouldTerminate`. With the gate off it is never turned on, so the Info.plist's sudden termination behaves as before. File › Restart adds its own hold (`HostRestart.request`), released if the quit is dropped or cancelled. It also marks `PreconfirmedQuit.Reason.restart`, so the quit skips "Quit Batty?"; the mark is cleared if the quit is dropped.
  - `HelpCatalog.sections(flags:)` (`HelpView(featureFlags:)`, built in `BattyApp` with `AppStateStore.shared.featureFlags`): lists `Help/13-keep-terminals-running.md` only with `ptyHost` (`HelpSection.requiredFlag`). The file ships in Prod's bundle, unlisted, and no other Help page links it. On flag removal: drop the gate (keep `requiredFlag` only if another flag uses it), link the page from `01-overview.md`, apply the `06-notifications.md` note above, and replace the page's untested "Logging out and restarting your Mac" paragraph with the #0726 D8 result.
  - "Embed Host" build phase: embeds `bin/BattyHost` and `co.sstools.Batty.beta.host.plist` for Beta only; Prod gets neither.
  - Flag-off tests: `FeatureFlagsTests.ptyHost*`, `HostSettingsModelTests.sectionHiddenWithFlagOff`, `HostAgentPlistTests.noProdHostPlistExists`, `PTYHostGateTests`, `TabRuntimeHostBackendTests.gateOffKeepsExecBackend`, `TabRuntimeHostBackendTests.flagOnOptInOffKeepsExecBackend`, `TabRuntimeHostBackendTests.flagOffOptInOnKeepsExecBackend`, `HostSessionPersistenceTests.gateOffNeverReadsOrWrites`, `HostRestartTests.menuItemNeedsTheFlagAndTheOptIn`, `AppStateStoreLayoutRestoreTests.noSnapshotKeepsTheSeededSession`, `HelpCatalogTests.keepTerminalsRunningPageNeedsThePTYHostFlag`.

- `remoteTerminals` (#0825, #0826; remove it in the release that ships remote terminals): the Belfry remote terminals client. On in Beta, off in Prod. Needs **both** the flag and the user's opt-in, `SettingsPreference.remoteTerminalsEnabledKey` (off by default, turned on in Settings › Advanced › Remote Terminals (Preview)). The client role does **not** need `ptyHost` or Keep terminals running: remote Tabs render through an `.inMemory` surface fed by the gateway and never touch BattyHost. The serving role, when built, adds that requirement. UI-test force-off override: `BATTY_UI_TEST_FORCE_REMOTE_TERMINALS_OFF=1` with `BATTY_UI_TEST_SCRIPT` set. Belfry is pinned by `revision:` in `BattyKit/Package.swift` (`7c54018d888a18878aac8a6101f044851bd95d94` since #0827, which includes Belfry 0017's unreadable-key fix); to re-pin, change that revision, run `swift package resolve` in `BattyKit`, run `./build.sh`, and commit both `Package.resolved` files (`BattyKit/` and the workspace's). The app and BattyKit link `BelfryProtocol` only; `BelfryIdentity` and `BelfryClient` are linked only by `BattyGatewayCore` (and the tests). Each later child (#0827 to #0835) appends its gate sites here. Gate sites:
  - `SettingsPreference.remoteTerminalsEnabled(flags:defaults:)`: the single gate, flag and opt-in. Called by `RemoteTerminalsSettingsModel.setEnabled` and `.refresh` (#0827): the BattyGateway agent is registered, and the app connects to it, only with the gate on. `refresh()` never registers.
  - "Embed Gateway" build phase (#0827): only Beta embeds `Contents/Resources/bin/BattyGateway` and `co.sstools.Batty.beta.gateway.plist`; Prod embeds neither and deletes any a previous Beta build left.
  - `AdvancedSettingsView`: shows the Remote Terminals (Preview) section only when `RemoteTerminalsSettingsModel.sectionVisible(flags:)`.
  - Flag-off tests: `FeatureFlagsTests.remoteTerminals*`, `FeatureFlagsTests.uiTestOverrideForcesRemoteTerminalsOff`, `FeatureFlagsTests.uiTestOverrideCannotForceRemoteTerminalsOn`, `RemoteTerminalsGateTests`, `RemoteTerminalsSettingsModelTests.sectionHiddenWithFlagOff`, `RemoteTerminalsSettingsModelTests.flagOffNeverRegistersEvenWhenToggled`, `RemoteTerminalsSettingsModelTests.nothingRegistersOrConnectsUntilTheUserTurnsItOn`, `GatewayAgentPlistTests.noProdGatewayPlistExists`, UI test `SettingsTests.testAdvancedSettingsHidesRemoteTerminalsWhenFlagForcedOff`.

## Retired flags

- `projects`: added in #0470, removed in 1.3.0 by #0504. Projects is always on in Prod and Beta.
- `terminalBackgrounds`: added in #0374, removed in 1.3.5 by #0544. Terminal backgrounds and see-through are always on in Prod and Beta.
- `agentIntegration`: added in #0647, removed in 1.5.0 by #0669. `batty mcp`, `batty agent install|context` and Settings → Advanced → Command Line and AI Agents are always on in Prod and Beta.
- `servers` (named `serverPane` until #0691): added in #0648, removed in 1.5.0 by #0670. The Servers toolbar list, Settings › General › Servers and `batty server` are always on in Prod and Beta.
- `compactSidebar`: added in #0679, removed in 1.5.0 by #0670. The symbols-only Sidebar rail, ⌥⌘B and divider drag-to-snap are always on in Prod and Beta.
