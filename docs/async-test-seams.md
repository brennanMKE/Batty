# Deterministic async test seams

`AGENTS.md` "Asynchronous tests (binding)" forbids making a unit test pass
by waiting — no `Task.sleep`/`Thread.sleep`/`usleep`/`asyncAfter`,
poll-until-deadline loops, or elapsed-time assertions. #0427 found about 84
sites in `BattyKit/Tests/` that broke that rule, spread across periodic
samplers, debounces, subprocess teardown, and app-level deferred work. #0428
built the shared pieces the #0427 children route through instead of each
inventing their own. This doc is where they live and how to use them.

## 1. Injected clock — `SchedulingClock`

`BattyKit/Sources/BattyKit/Runtime/SchedulingClock.swift` defines:

```swift
public protocol SchedulingClock: AnyObject, Sendable {
    nonisolated var now: Date { get }
    nonisolated var uptime: Duration { get }   // doesn't count time asleep
    nonisolated func sleep(for duration: Duration) async
    nonisolated func sleepStrictly(for duration: Duration) async   // not late; a limit another process counts too
}

public final class SystemClock: SchedulingClock { ... } // the real clock
```

Route a periodic or delayed loop through it instead of `Task.sleep`/`Date()`
directly:

```swift
private let clock: SchedulingClock
// init(..., clock: SchedulingClock = SystemClock()) — see below

samplingTask = Task { [weak self] in
    while true {
        await clock.sleep(for: interval)
        guard let self, !Task.isCancelled, self.lifecyclePhase == .active else { return }
        self.performSample()
    }
}
```

**Production default.** `clock: SchedulingClock = SystemClock()` — a
defaulted init parameter whose default is the *real* clock. Production
does not override it in a normal run (the one exception is
`AppStateStore.init`, which gives the Reminder scheduler a
`ManualSchedulingClock` when a UI-test launch sets both
`BATTY_UI_TEST_SCRIPT` and `BATTY_UI_TEST_REMINDER_CLOCK=manual`):
`ProcessStatusPaneContent` is reached only through
`SplitTree.makePane`, which constructs it with no `clock:` argument at all
(`SplitTree.swift`), so production genuinely relies on the default — one
fresh `SystemClock()` per content instance, since Swift re-evaluates a
default argument at each call site rather than sharing one. This is not the
#0359 mistake: #0359's dangerous default (`tabLookup = { _ in nil }`) was a
value that silently *disabled* a feature if a caller forgot to override it.
`SystemClock` is the opposite — relying on the default in production still
gets correct, real-time behavior; a test that forgets to override it gets
slow, real-time waits it will notice immediately as a flake, not silent
wrongness. Every test call site still injects the fake explicitly.

**Test fake — `TestClock`** (`BattyKit/Tests/BattyHostTestSupport/TestClock.swift`,
`nonisolated`/`@unchecked Sendable`, lock-guarded, not `@MainActor`; not
`public`, test-target-internal). Time never passes on its own:

```swift
let clock = TestClock()
// ... construct the production type with `clock:` ...
let task = Task { await clock.sleep(for: interval); ... }
#expect(await clock.waitForSleepers(1))            // real "a sleeper just registered" event
let fired = await clock.advance(by: .seconds(1))   // fires sleepers already due; returns how many
clock.pendingCount                                 // 0 once nothing is scheduled
```

`TestClock` is lock-guarded and thread-safe on its own terms rather than
actor-isolated, so registration and firing never depend on which executor
or priority a caller runs on. `advance(by:)` snapshots and removes every
currently-due sleeper in one locked step before resuming any of them, so it
only ever fires sleepers already registered at the instant it was called —
a sleeper a resumed remainder re-registers during the same call can never
also fire in it. It returns how many sleepers it actually fired, so a
caller expecting more ticks from one call gets a wrong number back, not
silence. `waitForSleepers(_ count:)` is the real registration event:
resumed synchronously, under the same lock, the instant `count` sleepers
are registered, and returns whether the threshold was actually reached (so
a test can tell a real registration apart from the hang-guard `bound`
expiring). The pattern for a periodic loop spanning several ticks is
`advance(by:)` then `await clock.waitForSleepers(1)`, once per tick — this
works regardless of priority or how much async work sits between one sleep
and the next.

`sleep(for:)` wraps its continuation in `withTaskCancellationHandler`, so
cancelling the caller removes and resumes its sleeper immediately —
matching `SystemClock`'s real `Task.sleep`, which wakes promptly on
cancellation instead of waiting out its duration — and `pendingCount`
reflects that the instant `Task.cancel()` runs, not eventually.
Registration itself also checks `Task.isCancelled` under the same lock the
cancellation handler uses, so a task that is already cancelled when it
calls `sleep(for:)` (or becomes cancelled in the narrow window between the
handler installing and registration taking the lock) still resumes
immediately instead of parking forever — both paths take the same lock, so
exactly one of them ever resumes a given sleeper.

`sleepMac(for:)` is `advance(by:)` for a Mac that slept: `now` moves and due
sleepers fire, `uptime` stands still. Judge whether another process took too
long by `uptime`, never by `now` (#1175).

See the type's own doc comment for the full detail, and `TestClockTests.swift`
for direct coverage: a lower-priority sleeper, real async work between
ticks, several concurrent sleepers, and cancellation — including an
already-cancelled task and cancellation racing registration, run many times
to exercise the narrow interleaving window. Virtual time is tracked as
exact integer nanoseconds rather than `Date`/`Double`, since repeated
`Double` addition can drift a deadline comparison off by a tick.

**Proving use:** `ProcessStatusPaneContent`'s sampler loop, and
`ProcessStatusPaneLifecycleWiringTests.aHiddenProcessStatusPaneDoesNotKeepSampling`
— hides the pane, asserts `pendingCount == 0` synchronously (cancellation
already ran), then advances many sampling intervals and asserts no new
sample — verified to fail (M5) when both the sampler loop's
`Task.isCancelled` check and its `lifecyclePhase == .active` guard are
removed together (removing only one is still caught by the other, so the
mutation that actually exercises this test removes both; the mutant loop is
allowed to busy-spin once cancelled, since `register` resumes an
already-cancelled task immediately).

The `SIGTERM` → `SIGKILL` grace period of `LMStudioDashboardPaneContent`,
`ProcessGitStatusScanner` and `PendingTeardownReapRegistry` runs through `SchedulingClock` too
(`TeardownReaper`, #0529, #0530): the content's and the scanner's
`teardownClock` (the scanner's is an init parameter), and the clock a
registry entry was registered with (`register(…, clock:)`, defaulting to
`SystemClock()`). The synchronous quit and drain paths block on the async
reap through `TeardownReaper.reapBlocking`, so a test drives the grace
period from a detached driver task (`waitForSleepers`, then `advance`)
while the main actor is blocked. Proving uses:
`LMStudioDashboardPaneContentTests.tearDownReturnsPromptlyEvenWhenBothChildrenIgnoreSIGTERM`,
`LMStudioDashboardWiringTests.tearDownAllPaneContentSynchronouslyForQuitKillsATermIgnoringSubprocess`,
`LMStudioDashboardWiringTests.registryDrainReapsATermIgnoringSubprocessLeftByAClosedPane`,
`ProcessGitStatusScannerTests.terminateAndWaitBrieflyReturnsImmediatelyEvenWhenTheProcessIgnoresSIGTERM`,
`ProcessGitStatusScannerTests.waitForPendingTeardownSynchronouslyBlocksUntilAStubbornProcessIsReaped`,
`ProcessGitStatusScannerTests.registryDrainReapsAStubbornProcessWithNoWaitForPendingTeardownCall`,
`PendingTeardownReapRegistryTests.drainSynchronouslyKillsAndReapsARegisteredSigtermIgnoringProcess`
and `PendingTeardownReapRegistryTests.drainSynchronouslyReapsEveryRegisteredEntryIndependently`.

## 2. Shared child-process readiness — `ChildProcessReadiness`

`BattyKit/Tests/BattyTestSupport/ChildProcessReadiness.swift` (test-only).
Awaits a child's "ready" signal as an event instead of blocking on
`availableData` with no bound, or polling a plain file with `Thread.sleep`:

```swift
// The test owns the child's stdout — `bound` defaults to `TestBounds.hangGuard`:
let ready = await ChildProcessReadiness.waitForData(on: pipe)

// The content's own factory owns stdout (a Pipe would race its handler):
ChildProcessReadiness.makeFIFO(at: path)   // before spawning the child
let ready = await ChildProcessReadiness.waitForFIFOReady(at: path)
```

A child writes into the FIFO with `ChildProcessReadiness.announce("ready", to: "'\(path)'")`, never with
`echo ready > path`: that waits in the open for a reader, and for good when the test process dies first (#1318).
The child must go on after it, because what is in a FIFO is lost when its last descriptor closes.

`bound` is a **hang guard only** — it resolves `false` on expiry, and that
is never how the wait normally succeeds. `ResumeOnce<T>`
(`BattyKit/Tests/BattyTestSupport/ResumeOnce.swift`) guarantees the readability
handler and the timeout, which fire from different queues, resume the
continuation exactly once between them; `TestClock.waitForSleepers` and
`TestTeardownReapGate.waitForParkedWaiter` (§1, §3) share the same type.
`ResumeOnce.setOnResumed(_:)` must be called before the instance is
published to any second party (installed as a handler, inserted into a
waiter registry, scheduled as a timeout) — every caller here builds whatever
the cleanup closure needs to reference first, wires it via `setOnResumed`,
and only then publishes the instance, so a concurrent `resume()` can never
observe the wiring half-done.

**Proving uses:** the pipe variant in `PendingTeardownReapRegistryTests`
(replacing its local `waitForReady(_ pipe:)`); the FIFO variant in
`LMStudioSIGTERMIgnoringFixture.waitForReadyFile` (replacing a
`Thread.sleep`-polled plain ready file). Direct coverage in
`ChildProcessReadinessTests.swift`.

## 3. Reap gate — `TeardownReapGate`

`BattyKit/Sources/BattyKit/Runtime/TeardownReapGate.swift`. Proves "returns
without blocking" *structurally* instead of by timing the call:

```swift
public protocol TeardownReapGate: Sendable {
    nonisolated func waitUntilOpen() async
}
public final class OpenTeardownReapGate: TeardownReapGate { ... } // production default, always open
```

Production relies on this default the same way it relies on `SystemClock()`
(§1): `GitStatusPaneContent.init` defaults `scanner:` to
`ProcessGitStatusScanner()` with no arguments, and `SplitTree.makePane`
constructs `GitStatusPaneContent` with only `directoryPath:` — no
production call site overrides `reapGate:`.

A conformer that defers work to a `Task.detached` (e.g.
`ProcessGitStatusScanner.scheduleTeardownReap`) awaits the gate before doing
that work:

```swift
let task = Task.detached { [weak self] in
    await gate.waitUntilOpen()
    await TeardownReaper.reap(process, bound: bound, label: label, clock: clock, logger: logger, logPrefix: "teardown")
    ...
}
```

A test injects `TestTeardownReapGate()` (`BattyKit/Tests/BattyKitTestSupport/TestTeardownReapGate.swift`)
held closed, triggers the deferred path, and **awaits
`gate.waitForParkedWaiter()` before asserting anything**: a closed gate only
proves something if a caller is actually parked on it, not merely that the
gate itself hasn't been opened. `waitForParkedWaiter(_:bound:)` returns
whether a waiter actually parked (hang-guard bounded, like every other seam
here), so `#expect(await gate.waitForParkedWaiter())` fails the test outright
if nothing ever parks — a closed-but-unparked gate proves nothing, and this
is what makes that distinction load-bearing rather than assumed. Once it
confirms a real waiter is parked, asserting the child is still alive is
airtight regardless of machine speed — no `elapsed < .milliseconds(50)`
guess needed. The test then calls `gate.open()` (kept in a `defer` too, so a
waiter is never leaked if an earlier assertion fails first) and awaits the
conformer's own `awaitPendingTeardownReapsForTesting()`.

**Proving use:**
`ProcessGitStatusScannerTests.terminateAndWaitBrieflyReturnsImmediatelyEvenWhenTheProcessIgnoresSIGTERM`
— verified to fail under all three mutations tried: `waitUntilOpen()` made
a no-op, the `await gate.waitUntilOpen()` call removed from
`scheduleTeardownReap` entirely, and the SIGKILL escalation in
`TeardownReaper.reap` skipped. Direct coverage, including a closed gate
parking its waiter until `open()`, in `TestTeardownReapGateTests.swift`.

## 4. Completion-signal conventions

Four shapes cover every #0427 site. Pick the one that already matches how
the production code exposes its work — never invent a fifth without adding
it here first.

| Shape | Use when | Example |
|---|---|---|
| Returned/exposed `Task` | Production starts a one-shot unit of async work | `AppStateStore.scheduleSummarization`'s summarization `Task` (#0433) |
| Callback / continuation | Production already has a callback, or a plain optional closure is the cheapest new seam | `AppStateStore.terminateHandler`, `Process.terminationHandler`, `GitStatusPaneContent.onScanResultHandledForTesting` (#0430) — fired once per `handleScanResult` call; the bounded wait for a specific count lives entirely in the test target (`ResumeOnce` + a cancellable `DispatchWorkItem`, matching `ChildProcessReadiness`), never in production |
| `AsyncStream` of events | A test awaits a *count* of repeated events and no single-closure slot is enough (more than one concurrent subscriber, or the events must be replayed) | LM Studio line-applied/poll-applied (#0429) |
| Injected clock/scheduler | The wait is purely time-based (a poll interval, a debounce, a sampling cadence) | §1 above |

For every shape:

- **Who creates it.** The production type itself, at the point it starts
  the work — never the test reaching in and fabricating one. A test-only
  accessor (`…ForTesting`, `internal` not `private`) exposes it to
  the test targets via `@testable import`.
- **Test-only vs. always-on.** Exposing a `Task` or wiring a callback that
  already exists in production (`terminateHandler`) is fine to leave
  always-on — it changes nothing about when or whether the work runs, only
  who else can observe it finishing. Reach for a `…ForTesting` seam instead
  when *no* completion signal exists at all in production and adding one
  isn't free (e.g. an `AsyncStream` nobody would otherwise subscribe to).
- **The hang-guard bound.** Every awaited completion still needs an upper
  bound so a genuine regression fails fast instead of hanging the suite —
  see `CrossWindowBehaviorTests.removeWindowOnLastWindowEventuallyTerminates`
  for the callback-shape pattern: a `CheckedContinuation` resumed from the
  real callback, raced against a `MainQueueProgressGuard` that also
  resumes it (`ResumeOnce` makes exactly one of the two count),
  so a regression that drops the callback entirely fails with a clear
  message after the bound instead of hanging forever. `ChildProcessReadiness`'s
  `bound` and `TestClock.waitForSleepers`'/`TestTeardownReapGate
  .waitForParkedWaiter`'s `bound` follow the same rule: the bound is
  failure-only, never the success path.

  Every one of those defaults routes through one shared constant,
  `TestBounds.hangGuard` (`BattyKit/Tests/BattyTestSupport/TestBounds.swift`,
  currently 60s) — not a per-helper literal (#0443). Because the bound is a
  failure guard only (`AGENTS.md` "Asynchronous tests"), raising it costs a
  passing run nothing: the pre-existing per-helper literals (5s/10s/15s/30s)
  sat too close to real MainActor-queueing delays under host load, so one
  generous shared value is strictly better than tuning each helper's
  literal independently. Full evidence — the bulk failures that motivated
  this, the deliberate-CPU-load diagnostic that characterized the delay,
  and the loaded runs at `TestBounds.hangGuard` that back ruling out a lost
  wakeup — is in `issues/0443.md` ("Evidence", "Work notes",
  "Verification"), not repeated here. Raising the bound again is not a fix
  for a *remaining* expiry: any
  expiry that survives at `TestBounds.hangGuard` is a signal bug to
  root-cause, not a reason to go higher.

  **The shared helpers use `MainQueueProgressGuard` by default**
  (`BattyTestSupport/MainQueueProgressGuard.swift`, #0678, #0979): `awaitBounded`,
  `awaitBoundedValue`, `AsyncMailbox.next` and `TestClock.waitForSleepers`,
  as well as `ProjectXPCTests.perform` and `GitStatusPaneContentTests`'
  `ScanGate`/`ScanHandledSignal`. A new guard for a wait that touches the
  main actor uses it too. A one-shot `asyncAfter` is only for a wait that
  never touches the main actor (a child process, a file event): in a full
  run every hop to the main actor waits behind the other tests' next steps,
  so two hops can take longer than the bound with nothing lost.

  The guard's interval is still `TestBounds.hangGuard`, but it expires
  only after two consecutive intervals in which the wait's progress count
  did not advance and a sentinel posted to `DispatchQueue.main` at the start
  of the interval ran `drainsPerInterval` (4) times, going to the back of
  the queue each time; an interval whose sentinel has not finished counts as
  backlogged and re-arms. So it expires only after at least 8 full drains
  with no progress. A deep main queue under load is not mistaken for a lost
  event, and a lost event on an idle queue fails in about two intervals. A
  wait with more hops than that should report progress. Its own tests, and
  tests of the helpers' expiry, drive it with
  `ManualProgressGuardScheduler`, never real time.
  `FakeSharedImageTransport.waitForHeldRead` uses it too, counting transport
  calls as progress (#0797), since a shared-image pass runs its first steps
  on the main actor before any transport call. `AsyncMailbox`
  (`BattyTestSupport/AsyncMailbox.swift`) counts `put` calls as progress.
  `awaitMainQueueBoundedValue` (beside the guard, #0859) is what
  `awaitBounded` and `awaitBoundedValue` forward to. A wait for a task that
  asks a server one question after another passes the calls as `progress`,
  as `RunCallWaits.finish` does with `RunCallProxy.progress` (#1337).

  No `.timeLimit` in `BattyKit/Tests` at or below `TestBounds.hangGuard`
  (#0570): Swift Testing counts it in wall-clock time from the test's start,
  including time spent queued for the main actor in a full parallel run.
  Never put one on a `@MainActor` suite whose awaits are already bounded;
  it fires before the guard can tell a backlog from a hang (#0859).
  In a `nonisolated` suite, bound each signal wait with
  `awaitBounded`/`awaitBoundedValue` and assert the result instead of
  adding a `.timeLimit` (#0861).

  Two categories are deliberately excluded from
  `TestBounds.hangGuard` and must keep their own literal:
  - The `0.2s` bounds in `ChildProcessReadinessTests` and
    `TestTeardownReapGateTests` — negative tests that expect the wait to
    expire and assert `false`; routing them through the 60s constant would
    make each of those tests take the full 60s to *pass*, not fail.
  - `PendingTeardownReapRegistry.register(process:label:bound:)`'s `bound`
    — production reap behavior, not a test wait.
- **Await the event, not a flag that is set on the way to it.** A flag that
  another thread sets under a lock can be true before the step the test needs
  has run. `HostTerminalBridge.isStarted` is true before the bridge has called
  `attach`, so a test that then emitted through `FakeTransport` could reach
  the previous attach's closure, whose events the bridge drops (#1301). For a
  hosted surface: `FakeTransport.duringAttach` or `duringStart` says that the
  bridge started, `session.waitForPendingOutput()` that the output is parsed,
  `TerminalViewState.onClose` that the surface closed. Put the callbacks into
  an `AsyncMailbox`. `awaitTerminalStatePublish` is only for work that is
  already on the main queue when the wait begins.
- **Never continue past a failed readiness wait as if it had succeeded.**
  `#expect(await clock.waitForSleepers(1))` *records* a `false` result but
  still lets the test carry on — and the rest of the test was written
  assuming the sleeper is there: `advance` fires nothing (nothing was
  registered yet to fire), a sleeper that then registers late parks
  instead, and a later `await task.value` blocks on a sleeper nothing will
  ever release. Use `guard` instead of a bare `#expect`, and make the
  failure branch actually release whatever the rest of the test would
  otherwise wait on:
  ```swift
  guard await clock.waitForSleepers(1) else {
      Issue.record("waitForSleepers(1) never reached its threshold")
      task.cancel()   // TestClock.sleep(for:) resumes on cancellation either way
      return
  }
  ```
  `TestClock`'s sleepers can always be released by cancelling the task that
  registered them, whether or not they'd actually registered yet.
  `TestTeardownReapGate`'s waiters cannot — `waitUntilOpen()` installs no
  cancellation handler, so the failure branch there must call `gate.open()`
  (and await the parked task) instead of `task.cancel()`. Pick whichever
  release actually applies to the type being waited on; never leave the
  branch as a bare `Issue.record` with nothing released, or the very
  `await` two lines later can still hang.
- **No production behavior change.** A `…ForTesting` accessor reads state;
  it must never gate *whether* production work happens. An injected
  seam's production default must be the real implementation (§1), not a
  test stand-in.

**Proving use (callback shape):**
`CrossWindowBehaviorTests.removeWindowOnLastWindowEventuallyTerminates`
(verified to fail — after its hang-guard bound, with a clear message, not a
hang — if the deferred terminate check's actuation is removed).

## 5. #0427's three "verify" questions

Answered here with evidence so #0429–#0432 can apply them without
re-deriving them.

1. **`posix_spawn` and argv readability.** Does XNU's `posix_spawn` return
   only after the new image's argv/env is set up, so `KERN_PROCARGS2` is
   immediately queryable? **Yes.** Structurally: XNU's exec path
   (`bsd/kern/kern_exec.c`) runs `exec_activate_image()` — which calls
   `exec_copyout_strings()` to lay out argv/envp on the new image's stack,
   the same data `KERN_PROCARGS2` reads back — synchronously as part of
   bringing up the new image, before the spawning thread returns to
   userspace with `posix_spawn`'s result. Verified empirically too, on
   this arm64 host
   (`ProcessInspectorTests.commandLineHandlesARealProcessWithAZeroLengthArgvZeroWithoutLeakingItsEnvironment`,
   its `usleep(50_000)` removed): 4/4 runs passed with zero delay. Owner
   #0431 can delete the sleep (or keep the finding on record if it wants a
   wider sample, including x86_64).
2. **`CLOCK_UPTIME_RAW`.** Is `clock_gettime_nsec_np(CLOCK_UPTIME_RAW)`
   exactly `mach_absolute_time()` converted to nanoseconds? **Yes** — this
   is documented, not just observed: `clock_gettime(3)`'s `CLOCK_UPTIME_RAW`
   entry states "the returned value is identical to the result of
   `mach_absolute_time()` after the appropriate `mach_timebase` conversion
   is applied." Verified empirically
   too: taking one `mach_absolute_time()` reading and one
   `CLOCK_UPTIME_RAW` reading back-to-back and comparing
   `Double(mach_absolute_time()) * MachTimebase.nanosecondsPerTick` against
   the raw `CLOCK_UPTIME_RAW` value, 5 such paired reads on this arm64 host
   all agreed to within a single tick's rounding (0-166ns). Owner #0431 can
   compare two `CLOCK_UPTIME_RAW` reads directly with no interval needed.
3. **When `Process.isRunning` flips after a reap.** Once a
   `Process.isRunning`-polling reap loop (`ProcessGitStatusScanner`'s
   `reapAfterTerminate`, `TeardownReaper.reap`, which `drainSynchronously`
   runs) returns, has the child already been `waitpid`-ed, so
   `kill(pid, 0)` fails immediately with no extra wait? **Yes**: a
   standalone experiment mirroring the registry's then-`reapAfterTerminate`,
   whose poll-then-SIGKILL loop now lives in `TeardownReaper.reap`
   (SIGTERM a trap-installing child, run the same poll-then-SIGKILL
   loop, then check `kill(pid, 0)` once with no wait) agreed 10/10 —
   `isRunning == false` and `kill(pid, 0) == -1, errno == ESRCH` held
   together every time. Owners #0430 (`ProcessGitStatusScannerTests
   .terminateAndWaitBrieflyReturnsImmediatelyEvenWhenTheProcessIgnoresSIGTERM`'s
   remaining kill-poll, lines 425-431 at `ba5171d5`) and #0432
   (`PendingTeardownReapRegistryTests`'s `:105-111` kill-poll) can replace
   their polls with a single check. #0428 already did this for
   `PendingTeardownReapRegistryTests.drainSynchronouslyKillsAndReapsARegisteredSigtermIgnoringProcess`'s
   own kill-poll — a forced, minimal side effect of that test becoming
   `async` for the readiness-helper migration (§2), which made its
   `Thread.sleep`-based retry loop illegal to keep as written.

## 6. Gotcha: a `@MainActor` timeout closure traps, and its `nonisolated` fix opens a lost-wakeup race (#0442)

Three #0427 children (#0429, #0430, #0433) independently hit the same pair of
traps while building the hang-guard bound §4 recommends. Both apply whenever a
completion-signal helper lives on a `@MainActor` test suite or type, which is
the common case under this package's `.defaultIsolation(MainActor.self)`.

**The trap: an inherited-isolation `DispatchWorkItem`.** A `DispatchWorkItem`
timeout closure written directly inside a `@MainActor`-isolated test suite or
method — exactly §4's `CheckedContinuation` + `DispatchWorkItem` hang-guard
pattern — infers `@MainActor` isolation by lexical closure capture, even
though nothing in the closure touches MainActor-isolated state.
`asyncAfter(deadline:execute:)` then runs that closure on a
`DispatchQueue.global` queue: a raw background thread with no Swift
Task/executor hop and no MainActor affinity at all. The Swift 6 runtime's
isolation check (`swift_task_checkIsolatedSwift`) catches the mismatch the
instant the timeout actually fires and traps — `EXC_BREAKPOINT`/`SIGTRAP` in
`dispatch_assert_queue_fail` — crashing the whole test process at the moment a
hang-guard bound expires, instead of failing that one test cleanly. #0429 also
saw this crash orphan live `sleep 60` children that were mid-test when it hit.
**The fix:** mark the helper method, or the whole type when it carries no
MainActor-isolated state of its own, `nonisolated`. That removes the inferred
isolation, and the closure runs correctly on whatever queue `asyncAfter` chose.

**The related lost wakeup.** The fix above routes the wait itself through a
`nonisolated` async function, which really does hop off MainActor onto the
global concurrent executor — that hop is a consequence of the same
`nonisolated` change that fixes the trap above. But the hop opens a race: a
MainActor-side `signal()` (called from the production
callback the test is awaiting) can run — and find no waiter registered yet —
before the wait has actually reached its own `withCheckedContinuation`
registration. A `signal()` that wins that race is silently dropped, and the
wait then only ever resolves via its hang-guard timeout, never from the real
event. The fix is a lock-guarded boolean flag, checked **twice**: once before
starting registration at all (the common case — already signaled, resolve
immediately, no continuation needed), and again *inside* the continuation's
registration closure, under the same lock `signal()` takes — so a `signal()`
landing anywhere in the gap between those two checks is still observed rather
than lost.

**Applied in this codebase** (line numbers exact as of this file's current
HEAD; a line number can drift as the cited file changes):

- `MainQueueProgressGuard` (#0979) — its `progress` and `onExpire`
  parameters are `@Sendable`, so closures written in a `@MainActor` type
  don't inherit its isolation. `ResumeOnce.setOnResumed`'s parameter isn't,
  so guards built in `@MainActor` code pass it `{ @Sendable in … }`
  (`CloseCancelsAIWorkTests`' `GatedSuggester.waitUntilStarted`).
- `LMStudioDashboardPaneContentTests.swift:1171-1178` — `EventCounter` is
  `nonisolated` on the type itself, "not just its methods: ... without it
  `awaitCount`'s hang guard ... would trip a
  `dispatch_assert_queue` trap the instant a bound actually expired
  (reproduced while mutation-checking #0429: a real regression's timeout
  crashed the test process instead of failing it)". Its `awaitCount(_:bound:)`
  (`:1227-1246`) folds the "already satisfied" check and the waiter
  registration into one locked block instead of two separate checks, since
  both happen under the same `NSLock` acquisition here.
- `GitStatusPaneContentTests.swift:194-265` — `ScanHandledSignal` documents
  both halves explicitly: the trap in its class doc comment (`:194-208`), and
  the lost-wakeup fix in `isSignaled`'s doc comment (`:211-226`).
  `wait(bound:)` checks `isSignaled` at `:247-248` (before registering) and
  again at `:254` (inside the registration closure, under the same lock
  `signal()` takes at `:234-239`) (#0430).

**The XPC twin.** The identical inherited-isolation trap hits Objective-C
callback closures passed to XPC APIs (`remoteObjectProxyWithErrorHandler`,
`interruptionHandler`, `invalidationHandler`) for the same reason: a closure
written inside a `@MainActor`-isolated scope infers that isolation, then gets
invoked from a queue XPC controls, not a Swift executor. See
`docs/xpc/swift-concurrency-and-xpc.md` §1 (`SIGTRAP`/
`_swift_task_checkIsolatedSwift`, and the quick-reference table's matching
row) and `docs/xpc/FINDINGS.md:122` — not repeated here.

## 7. Signals: `ProcessSignal`, `TestChildSpawner`, `.auditsSignals` and the canaries (#0676)

Unit tests run on the host, so a test must never signal a process it didn't start.

- **`ProcessSignal`** (`BattyKit/Sources/BattyKit/Runtime/ProcessSignal.swift`) is the only code that calls `kill`/`killpg` with a real signal; `SignalCallSiteAuditTests.onlyTheSeamSendsSignals` fails on any other `kill(`, `killpg(`, `.terminate()` or `.interrupt()` in `Sources/BattyKit`, `Sources/BattyServe` or `Tests/` (`kill(pid, 0)` probes are fine). It always refuses pid ≤ 0, group ≤ 1 and our own group. `send(_:to: Process)` sends only while the `Process` is running and its pid's parent is still us, so a pid Foundation has reaped is never hit.
- **`ProcessSignal.audit`** is nil in production. `SignalAudit.ensureInstalled()` (called by `ChildProcessFixture`, `TestChildSpawner` and the `.auditsSignals` suite trait) sets it to refuse, record and `Issue.record` any send to a pid or group the run didn't spawn, or already reaped, or that another test spawned.
- **`TestChildSpawner.spawn`** is the `posix_spawn` helper: it registers the child, resets signal dispositions and mask, and returns an `OwnedChild` whose `signal`/`signalGroup` refuse after `reap()`.
- **Canaries.** The first install starts two trap canaries (one in its own group with a `batty-0486` path, one in the runner's group). `SignalCanary.check()` is non-blocking; findings are recorded after every `.auditsSignals` test and in `ChildProcessFixture.killAndReapAll`.
- **Don't copy an Apple platform binary to run it** (e.g. `/bin/cat` to a temp path): the kernel SIGKILLs the copy ("Code Signature Invalid") moments after exec. Re-sign the copy ad hoc, as `ProcessFollowByNameTests.uniqueCatCopy` does. `ChildProcessFixture.deathReport(for:)` tells you how a child ended.

## 8. Child processes: no main-actor waits, no timed lifetimes (#0677)

Three rules for every child a BattyKit test spawns:

- **No blocking wait on the main actor.** `Process.waitUntilExit()`, a blocking `waitpid`, `OwnedChild.reapNow()` and the synchronous `ChildProcessFixture.killAndReap`/`killAndReapAll` stall every other main-actor test while they wait. Use them only from `nonisolated` code.
- **No child that lives on a wall-clock timer.** A `sleep 30` child either outlives its test or, under load, dies before the test is done with it. A child that must stay alive holds a stdin pipe nobody writes to (`/bin/cat`), and ends when it is killed or the pipe closes. A self-exiting child (`sleep 0.05`, `chmod`) is fine; await its exit.
- **Every child ends by itself when the test process is gone, at every step of its script** (#1318). A run can be killed at any moment, and then no `defer` runs. A child that has only its stdin pipe to end it must not wait for anything else before it reads that pipe. So a script never opens a FIFO only for reading or only for writing (`read x < fifo`, `cat fifo`, `echo ready > fifo`), and never ends in `tail -f /dev/null` or `kill -STOP $$`. The one exception is a script in a terminal that leaves SIGHUP at its default: the hangup ends it wherever it waits.

Helpers (`ChildProcessFixture.swift`, `SignalAudit.swift`):

- `ChildProcessFixture.exitEvent(of:)` returns a closure that resolves `true` once the process has exited and been reaped. Create it **before** `run()`: it installs the `terminationHandler`, which `ChildProcessFixture.run` chains.
- `ChildProcessFixture.killAndAwaitExit(_:)` and `fixture.killAndAwaitAll()` `SIGKILL` and reap off the main actor, recording an issue if the hang guard expires.
- `TestChildSpawner.spawnHeld(...)` spawns with a held stdin pipe; the returned `OwnedChild` owns its write end. Reap with `await child.reap()`.
- `ChildLifeline` (`ChildLifetime.swift`) is for a child whose stdin the test can't choose, because production code gives it `/dev/null` or a terminal. It is a FIFO that the test process holds open. The script starts with `\(lifeline.attach)` and ends in `\(ChildLifeline.hold)`, or reads `<&4`; it gets EOF on `release()` and when the test process ends. Always keep it with `defer { lifeline.release() }`: Swift may free it after its last use, and the child then ends too early.
- `StandInParent` (`Support/StandInParent.swift`) proves the third rule for a script: it starts the script under a shell that plays the test process, `die()` kills that shell, and `child.hasEnded()` awaits the end of the script as an event. With `defer { await parent.finish() }` a script that stays fails the test and is killed by its saved pid.

A `@MainActor` suite cleans up with `defer { await ChildProcessFixture.killAndAwaitExit(process) }` or `defer { await fixture.killAndAwaitAll() }`; Swift accepts `await` in a `defer` of an `async` function.

`ChildProcessWaitAuditTests` scans `Tests/` for all three rules. Allowlisted: `ChildProcessFixture.swift`, `SignalAudit.swift`, `AtlasOwnershipExperimentTests.swift` (slow tier) and the audit's own file. The scan is lexical: a wait counts as `nonisolated` when its enclosing `func` (or the attribute line above it) or its top-level declaration (or that declaration's attributes) says so. So a blocking wait inside a `Task.detached` closure in a main-actor function is still flagged (route it through a helper), and a `sleep` child whose argument is built at run time is not seen. For the third rule it knows only `tail -f /dev/null`, `kill -STOP` and a FIFO made in a file that isn't in `fifoFiles`; it doesn't see a script that ignores SIGHUP in a terminal, nor a new bad script in a listed file.

### Child exit before the child is reapable: `ChildWaiting` and `ProcessExitObserving` (#0811)

XNU raises `NOTE_EXIT` before the child becomes a zombie, so `waitpid(pid, &status, WNOHANG)` right after the exit event can return 0, and the event never repeats. `ChildReaper` (`HostProtocol`) handles it by finishing with a blocking `waitpid` on a background queue; `InProcessPTYTransport` and `ProcessChildWatcher` both use it. To test that window without luck, inject a `ChildWaiting` that answers `.running` to non-blocking waits and a `ProcessExitObserving` the test fires by hand. `ChildReaperTests/exitEventBeforeReapableFallsBackToABlockingWait()` and `InProcessPTYTransportTests/exitNotifiedBeforeReapableStillReportsExited()` are the proving tests; `ScriptedChildWaiter` and `ManualProcessExitObserver` in `ChildReaperTests.swift` are the fakes. A fake that calls a blocking `waitpid` lives in a `nonisolated` type, per the audit above.

## 9. Pipes and sockets: no SIGPIPE (#0810)

The test process, like the app, keeps SIGPIPE at its default, so one write to a pipe or socket whose reader is gone kills the whole run (every unfinished test then reports as failed). Only BattyHost and BattyGateway ignore SIGPIPE process-wide.

- Any fd that test or production code writes in-process gets `SIGPIPESuppression.apply(to:)` (`HostProtocol`). It sets `F_SETNOSIGPIPE`, which covers pipes and sockets, is harmless on a PTY master, and stays with the open file description across `dup` and fd passing. The write then fails with `EPIPE`.
- After closing a peer, wait for `EV_EOF` from `EVFILT_WRITE` before a write that has to fail (`peerIsGone` in `SIGPIPESuppressionTests.swift`): a shell that another test just forked can still hold a copy of the closed end (#1342).
- Never change the process's SIGPIPE disposition in a test. A test that needs a non-default disposition to prove something uses another signal (`PTYShimTests/childSignalDispositionsAreDefault()` uses SIGVTALRM).
- `SIGPIPEAuditTests` scans `Sources/` and `Tests/` and requires `SIGPIPESuppression.apply` within 8 lines of every `socketpair(` and `pipe(&`. Its allowlist names each exempt file with the reason. `FakePTYSpawner.suppressesSIGPIPE = false` leaves a fake master unprotected, to prove the code under test protects it.

## 10. Folders that don't answer: `FolderDisk` and `HeldFolderDisk` (#1108)

The app reads the user's folders only through `LocalFolders`, which runs `FolderDisk`'s closures on threads of their own (`FolderReads`). `HeldFolders` (`HeldFolderDisk.swift`) is the whole set for a test: a made-up disk, a `TestClock`, and `LocalFolders` over both.

- `disk.hold(path)` makes every look at `path`, and at anything in it, wait until `release(path)` or `releaseAll()`. Release in a `defer`: the looks are real threads. On the main thread a held path isn't held, but the look is recorded, so `#expect(!disk.touchedTheMainThread)` fails instead of the test hanging.
- `await disk.started.next()` is "the read has started", `await returned.next()` is "a read returned, in time or not, and its answer is kept".
- To let a wait run out: `await clock.waitForSleepers(n)`, then `clock.advance(by: .seconds(1))`. `n` is one per caller plus one for each running read.
- What a report leaves waiting is returned: `await store.handleWorkingDirectoryChange(forTabID: id)?.value`. A test that asserts that nothing happened awaits it first. A remembered name must apply without an await.
- A test on real temporary folders passes `localFolders: .unhurried()`, the real disk without a time limit, so a busy machine can't make a folder look dead.
- Limits run by `uptime`: `clock.sleepMac(for:)` ends the clock's sleeps, but the waits start again for the time that is left. Await `waitForSleepers` before the next `advance`.

## 11. No real alert, sheet or panel (#1109, #1167)

`ModalAlert.run` and `ProjectConflictAlert` show nothing in a test process and record an issue in the running test, so a test that reaches one by accident fails instead of covering the user's screen. `ModalAlert` finds the function that records it by name (`Support/ModalAlertGuard.swift`), so this also holds under `swift test`. Other code that shows a sheet or panel asks `ModalAlert.mayShow` first, as `ProjectOpenPresenter.folderPanel` and `ProjectConflictAlert.ask` do. A test passes `runModal` to stand in for the loop, and `ModalLoopProbe.outcome` tells whether the main queue runs meanwhile. An alert handed to the run loop also comes up when another test runs the main run loop from its own main-queue block (`ModalLoopProbe.runBlocks`, `RunLoop.main.run`, `Process.waitUntilExit()` on the main actor). The probe answers `.nested` there, and `outcome` asks again. Await `store.projectOpenTask` before a test removes its folders, or its open fails and ends here.

Don't expect something to still be in an `NSCache`: macOS may empty one at any time. Count what the code does when it is gone, as `HostedThumbnailLoaderTests` counts decodes.

## 12. No program of the user's (#1275)

A child that a test starts by accident can outlive the test process: 286 real `lms log stream` stayed behind after each full run. `BattyTestBootstrap` therefore asks `BattyTestSupport/ProgramLaunchGuard.swift` before any `Process` starts. A test may start the few tools of macOS that the guard names (`sh`, `cat`, `sleep` and the like), `git` outside the folders in the user's home, and what it made in the temporary directory. Anything else doesn't start, and the test fails. Inject a fake: `makeViewContent` for a restore, `contentFactory` for a Pane or a Project, a runner or launcher elsewhere. The guard doesn't see what a script given to a shell starts, nor `posix_spawn`.

## 13. The temporary folder (#1287)

A test process has a temporary folder of its own, `batty-ut-<pid>-<start time>` in the user's. `NSTemporaryDirectory()`, `FileManager.temporaryDirectory`, `TestTemporaryDirectory.runRoot` and `TMPDIR` all give it, to the tests, to Batty's code and to its packages. `BattyTestBootstrap` makes it before any test and removes it when the process ends. If the process was killed, the next run removes it.

- **Removing a fixture's own folder is still good,** so that a run doesn't fill the disk, but nothing depends on it.
- **Don't use `URL.temporaryDirectory`, `_CS_DARWIN_USER_TEMP_DIR` or a path in `/tmp`:** those lead to the user's folders. In a shell script use `$TMPDIR`; `mktemp` without a full path ignores it.
- **Keep the name of a socket's folder short.** About 25 characters are left for the folder and the socket.
- **A run of `build.sh unit` fails for what it leaves outside,** with the paths below "Left behind by the tests". It sees what the test process itself made in the user's temporary folder or in `/tmp`, not what a program made that it started.
- **What the next run may remove** is decided in `BattyTestFolder.m` (`BattyIsFolderOfDeadRun`): the exact name, a mark on the folder with the same name, the same user, no running process with that pid and start time, and no lock (a process holds the lock of its own folder until it ends). Never widen it to an age or a pattern.

## 14. The rule in full, and its one decided exception

Moved from `AGENTS.md` (#1384), which keeps the short version. Binding.

**Never make a unit test pass by waiting.** No `Task.sleep`, `Thread.sleep`, `usleep`,
`DispatchQueue.asyncAfter`, or poll-until-deadline loops to "give async work time to finish",
and no assertions on elapsed wall-clock time. They make tests slow and unreliable under load
(#0423 is the record of what that costs).

- Assert only once the code under test has **signalled** completion: `await` the async API
  itself, await a `Task`/handle the code returns or exposes for testing, use a
  continuation, `AsyncStream`, callback or event the production code emits, or
  `confirmation(...)` in Swift Testing.
- If the production code offers no completion signal, add one (a returned `Task`, a
  completion callback, an event stream, an injected clock/scheduler) rather than waiting in
  the test. A test-only seam must not change production behaviour.
- Periodic work (samplers, pollers, backoff) is driven through an injected clock or
  scheduler the test advances explicitly, not by letting real time pass.
- External processes signal readiness through a pipe or file the test awaits as an event
  (e.g. a `FileHandle` readability handler), not by sleeping until they're probably ready.
- A test that blocks on a child process (`waitUntilExit`, synchronous `git`) must not do it on
  the main actor, or it stalls every other test in the run: make the test and its fixtures
  `nonisolated`, as in `ProcessGitStatusScannerTests`.
- "Returns without blocking" is proven structurally — the work runs on a task or scheduler
  the test controls — not by timing the call.
- Every await in a test still has an upper bound so a regression fails instead of hanging,
  but that bound is a failure guard, never the mechanism the test relies on.

**Exception, decided (#0433 audit): `awaitTerminalStatePublish`.** `TerminalStatePublishing.swift`
polls a predicate for up to `maxTurns` real `DispatchQueue.main.async` hops, checking the
predicate after every hop and returning the instant it's true. It stays as-is rather than
becoming an awaited event, because the thing it waits for — `TerminalViewState`'s `publishSoon`,
which coalesces each `@Published` write made from a delegate callback per key (newest value wins;
bell rings are summed) and schedules one flush per batch through `terminalRunOnMainNextTurn`,
an unconditional `DispatchQueue.main.async` — lives in the `libghostty-spm`
package (our fork, see `docs/libghostty-fork.md`), at
`BattyKit/.build/checkouts/libghostty-spm/Sources/GhosttyTerminal/State/TerminalViewState+Delegate.swift`,
not in BattyKit's own sources, and exposes no publish-completion callback to await instead. This
is not a fixed-window wait: the main dispatch queue is FIFO, so a `publishSoon` flush already
scheduled runs before this helper's own turn does (an intermediate value, X→Y→X on one key
before the flush, is never observable, so a predicate must target the final value), the predicate is rechecked after every real
turn (never assumed true after N), and `maxTurns` is a hang-guard on a regression, not the
number of turns the test relies on. This is the pattern other turn-bounded main-queue hops in
this codebase should copy when no completion event can be added (e.g. `PaneViewRenderTests.pump`)
— it is deliberately distinct from a `Task.sleep`/`RunLoop.main.run(until:)` wait, which blocks
for a duration regardless of whether the awaited write already landed.
