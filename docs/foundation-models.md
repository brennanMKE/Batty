# Apple Foundation Models in Batty

Batty uses Apple's on-device Foundation Models framework (Apple
Intelligence) for three small jobs:

| Feature | What it produces | Where it shows | Issue |
|---|---|---|---|
| Session auto-naming | a 2–4 word Session title | Sidebar Session row | #0231, #0232 |
| Tab auto-naming | a 2–4 word Tab name | Tab chip, and the Sidebar Pane row for a Pane's first Tab | #0260 |
| Bell summaries | a short phrase describing a bell notification | Bell Feed row | #0246 |
| Session symbols | a curated SF Symbol for a Session in a project folder | Sidebar Session row | #0725 |
| Session color and symbol on settle | a Session color no other open Session uses, and a curated SF Symbol, once per Session | Sidebar Session row | #0924 |

Settings toggles for these were added in #0233 (naming) and #0246
(summaries).

Every feature is **optional**. Batty works the same without the model:
when the model is unavailable, turned off, fails, or gives a poor answer,
the feature does nothing and the deterministic behavior stays in place.
No code path waits on the model before showing something to the user.

All inference runs on the device. Nothing is sent over the network.

## Availability and gating

The app's deployment target is macOS 15.6. Foundation Models needs macOS 26,
so availability is checked in layers:

1. **Compile time**: `#if canImport(FoundationModels)`. The code still
   builds with an SDK that doesn't have the framework.
2. **OS version**: the `makeIfAvailable()` factories return `nil` before
   macOS 26. `BattyApp.swift` wires the results into
   `AppStateStore.shared.nameSuggester` and `.notificationSummarizer`. If
   either is `nil`, that feature is off for the whole process.
3. **Model state, checked on every call**:
   `SystemLanguageModel.default.availability` must be `.available`. That
   covers Apple Intelligence being turned off and the model not yet being
   downloaded. Because the check runs on every call, turning Apple
   Intelligence on takes effect without relaunching Batty.
4. **User setting, checked on every call**:
   - Settings → General → Session Naming → "Use Apple Intelligence to
     suggest names" (`SettingsPreference.autoNameWithAIKey`). Controls
     both Session and Tab naming.
   - Settings → Notifications → Bell → "Use Apple Intelligence to summarize
     notifications" (`summarizeNotificationsWithAIKey`).

   - Settings → General → Session Naming → "Use Apple Intelligence to
     choose session symbols" (`autoSymbolWithAIKey`). Defaults to **off**.
   - Settings → General → Session Naming → "Use Apple Intelligence to pick
     a color and symbol for each session" (`autoAppearanceWithAIKey`).
     Defaults to **on** (the user's decision, #0928; an exception to
     progressive disclosure). While it is on, the symbols toggle above is
     shown disabled with "Included in the color and symbol choice below.
     Turn that off to choose symbols on every directory change."

   Names, summaries and the color-and-symbol pick default to **on**; the
   symbols toggle defaults to **off**. Their `resolved…()` accessors return the default
   when the key has never been written. Before macOS 26 the toggles are
   disabled and show "Requires macOS 26". They check only the OS version,
   not whether the model is actually available.

## Code map

| File | Role |
|---|---|
| `BattyKit/Sources/BattyKit/ProjectName/SessionNameSuggester.swift` | `SessionNameSuggesting` protocol, `FoundationModelsNameSuggester`, the `readFile`/`setSessionName` tools, `SessionNameSuggestion.sanitize` |
| `BattyKit/Sources/BattyKit/ProjectName/SessionSymbolSuggester.swift` | `SessionSymbolSuggesting` protocol, `FoundationModelsSymbolSuggester`, the `SymbolChoice` enum, and the `SessionSymbolConfidence` agreement gate |
| `BattyKit/Sources/BattyKit/ProjectName/SessionAppearanceSuggester.swift` | `FoundationModelsAppearanceSuggester`, the `ColorChoice` enum (mirrors `SessionColor`) and the `AppearanceAnswer` schema |
| `BattyKit/Sources/BattyKit/ProjectName/SessionAppearancePicker.swift` | `SessionAppearanceSuggesting` protocol, the request and answer types, and the pure color-uniqueness and used-symbol logic |
| `BattyKit/Sources/BattyKit/ProjectName/GitRepositoryName.swift` | Parses only the repository name out of `.git/config`; never the URL, host, user or credentials |
| `BattyKit/Sources/BattyKit/Runtime/AppStateStore+SessionAppearance.swift` | The settle timer, eligibility, the request, and applying the pick |
| `BattyKit/Sources/BattyKit/ProjectName/NotificationSummarizer.swift` | `NotificationSummarizing` protocol, `FoundationModelsNotificationSummarizer`, `NotificationSummary.sanitize` |
| `BattyKit/Sources/BattyKit/Runtime/AppStateStore.swift` | Scheduling, cancellation, the in-memory cache, and applying results (Session, Tab, and bell) |
| `BattyKit/Sources/BattyKit/Util/TabTitleFormatter.swift` | Decides where the AI Tab name ranks among a Tab chip's title sources |
| `BattyKit/Sources/BattyKit/Runtime/BellFeedStore.swift` | `BellFeedEntry.summary`, and `updateSummary(_:forEntryID:)`, the only way a summary gets written |
| `BattyKit/Sources/BattyKit/Views/SettingsView.swift`, `Settings/SettingsPreferences.swift` | The toggles and their defaults |
| `Batty/BattyApp.swift` | Wires the suggester and summarizer into `AppStateStore` |

The rest of the app depends only on the two protocols, so tests can
substitute fakes, and the Foundation Models types stay confined to the two
`ProjectName/` files.

## Session and Tab naming

### Where the AI step fits

Naming is triggered when a Terminal Session's working directory changes.
`PaneView` wires `onWorkingDirectoryChange` to call
`AppStateStore.handleWorkingDirectoryChange(forTabID:)` (Session) and
`updateTabAutoName(for:)` (Tab), and also calls them once when that wiring is
set up.

For a **Session**, the AI is the last resort in a deterministic chain:

1. `SessionNameCache` hit (a name the user typed before for this
   directory).
2. Project-name rules (`ProjectNameResolver`), if "Name sessions from
   project files" is on.
3. Otherwise the default `Session N`. **Only here** does the AI step run.

Session naming only applies to single-Pane Sessions whose user hasn't
renamed them (`titleOverride == false`), and it follows only the anchor
Tab's directory. See #0213 for why multi-Pane Sessions are skipped.

For a **Tab**, every Tab in every Pane gets its own suggestion from its own
directory, unless the user renamed that Tab (`titleOverride != nil`). The
result goes into `TabRuntime.aiSuggestedName`. `TabTitleFormatter` ranks it
**below** a home-directory `~`, the running command, and the shell's own
title, and **above** the project name and the prettified path.

### The model call

`FoundationModelsNameSuggester.suggestName(forPath:)` creates a new
`LanguageModelSession` for each request, so no context is shared with any
other model use. It uses **tool calling**, added in #0232:

- The prompt contains the folder path and up to 20 non-hidden top-level
  entries, sorted, with `(folder)` after each directory.
- `readFile(fileName:)` returns up to the first 4 KB of **one top-level
  file from that listing**. Any other name is rejected, which rules out
  path traversal. It checks `isReadableFile` (`access(2)`) before
  `open(2)`, so it never triggers a macOS privacy (TCC) consent prompt. It
  returns short messages the model can act on for a directory, an empty
  file, a non-UTF-8 file, or a file it isn't permitted to read. The
  instructions tell the model to read at most 2–3 files.
- `setSessionName(name:)` saves the answer in a `SuggestedNameBox`. The
  first call wins, and later calls are reported back as ignored.
- The model's final text reply is **ignored**. If it finishes without
  calling `setSessionName`, that means "no good name" (temporary folders,
  hashes, untitled folders).

The same suggester serves both Session and Tab naming. Its protocol and
tools are named for Sessions only because Session naming came first.

### Validation and applying results

- `SessionNameSuggestion.sanitize` strips quotes and rejects `NONE`, empty
  names, names over 40 characters or 4 words, and anything other than
  letters, digits, spaces, `-`, and `_`.
- Results, including "no name", are cached per directory in
  `nameSuggestionMemo`. The cache holds at most 256 entries and is cleared
  when full. Session and Tab naming share it, so one model call covers
  every Tab in the same directory. It is **never persisted**: AI names are
  recomputed on each launch.
- Only one request per Session or Tab runs at a time
  (`nameSuggestionTasks`, `tabNameSuggestionTasks`). A repeat report of the
  same directory keeps the running request. A new directory cancels it and
  starts another.
- Results are applied only if nothing changed in the meantime. For a
  Session: it still exists, still has one Pane, hasn't been renamed, its
  directory is unchanged, and its title is still the default. For a Tab:
  no user rename and the same directory.
- An AI name **never** writes `SessionNameCache` or sets `titleOverride`.
  It carries the same weight as a rules-derived name: the next `cd`
  recomputes it, and only an explicit user rename is stored. A user rename
  cancels any request in progress. Reset Title, or committing an empty
  rename, starts Tab auto-naming again right away.

## Session symbols

On an anchor-cwd change of a single-Pane Session with the toggle on,
`AppStateStore.applySessionSymbol` asks for a symbol when the folder is a
project directory with a project signal: a `project-name-rules.json` rule
detects it (`ProjectNameResolver.Resolver.matchedRuleID`), or it holds
`.git` and a README.

- **Closed vocabulary.** The model answers a `@Generable` `SymbolAnswer`:
  a `SymbolChoice` (the 37 `ProjectSymbol` cases plus `none`) and a
  self-reported `high`/`medium`/`low` confidence. It reads files only
  through `readFile`. A new `LanguageModelSession` per request.
- **Agreement gate.** The model reports no calibrated probability, so
  `SessionSymbolConfidence.accept` keeps a pick only when it is in the
  small set of symbols the table lists for the detected rule (at `high` or
  `medium`), or, with no table entry, only at `high`. `low` and `none` are
  always dropped. The table never sets a symbol on its own.
- **Precedence**, highest first: the Project's symbol, the user's symbol
  (pinned or remembered for the folder), the AI symbol, the dot. The AI
  symbol is never written to `SessionNameCache` and never sets
  `symbolOverride`.
- The dot shows until the answer arrives. Accepted results, `nil`
  included, are memoized per cwd in memory only. Leaving the folder or
  turning the toggle off returns the dot on the next report. Reset Symbol
  declines the AI symbol in that folder for the life of the Session.
- `applySuggestedSymbol` discards a result when the Session closed, split,
  changed cwd, got a user or remembered symbol, or the toggle went off.

## Session colors and symbols on settle

With "Use Apple Intelligence to pick a color and symbol for each session"
on (#0924, on by default since #0928), a plain Session that **settles** gets one pick of a color and a
symbol.

- **Settle.** Every anchor-cwd report calls
  `AppStateStore.scheduleAppearanceSettle`. When the folder counts as a
  project (`ProjectFolderSignal`, below), a timer of
  `appearanceSettleInterval` (10 s) starts on the injected
  `appearanceClock`. A report for the same folder keeps the timer; a
  different folder restarts it; closing the Session or making it
  ineligible cancels it.
- **Project folders** (`ProjectFolderSignal.resolve`). A folder counts
  when it has a project-file rule match, is a git root (a `.git`
  directory or file, so a worktree counts), or is inside a git work tree.
  Broader than #0725's `hasProjectSignal`, which is unchanged. The walk up
  lists nothing: it reads each ancestor's volume identifier and checks for
  `<ancestor>/.git`. The git root it finds is then listed, for its rule and
  as the folder shown to the model. The walk stops before
  the home folder (a dotfiles repository at `~` doesn't make everything a
  project), at `/`, at a volume boundary, and doesn't run on a non-local
  volume. The model is shown the project root: the cwd when it has a
  project file, otherwise the git root, whose rule (if any) feeds the
  symbol gate. The repository name comes from the git root.
- **Hands off.** The whole Session is skipped when it has a pinned color
  or symbol, came from a Project, its folder has a remembered color or
  symbol, or it has more than one Pane. Reset Symbol declines the pick
  only in the folder where it was pressed (`declinedAISymbolCWD == cwd`),
  as #0725 does. This is checked when the timer starts, when it fires, and
  again when the answer arrives.
- **Inputs.** The folder path, the top-level listing, `readFile`
  excerpts, the git remote's repository name only
  (`GitRepositoryName`), the colors no other open Session in any Window
  uses (`SessionAppearancePicker.availableColors`; every least-used one
  once all ten are taken), and the curated symbols other Sessions show.
- **Color uniqueness is Batty's job.** The used colors are recomputed when
  the answer arrives; a color outside that set is replaced by the first
  available one.
- **Symbol.** #0725's agreement gate decides. The model is asked to prefer
  an unused symbol, but relevance wins: a duplicate is accepted.
- **Once per Session, never remembered.** The pick sets
  `appearancePicked` and `pickedSymbolName` on the `SessionRuntime` only.
  It never sets `colorOverride`/`symbolOverride` and never writes
  `SessionNameCache`, so a new Session in the same folder gets its own
  pick. A `cd` keeps it (`applySessionSymbol` ranks the picked symbol
  below a remembered one and above the AI symbol). Reset Symbol returns the
  dot for good.
- **One model call per folder per Session.** The cwd and the project root
  go into `SessionRuntime.appearanceTriedFolders` just before the model is
  called, whatever the answer, and a recorded folder or root never starts
  another timer in that Session, so subfolders of one repository share one
  call and an unavailable model isn't asked again on every prompt. A `nil`
  answer (model unavailable or failed), or one that changes neither the
  color nor the symbol (the color resolves to the Session's own and the
  gate drops the symbol), leaves the Session unpicked, so a settle in
  another project can still try. Turning the toggle
  off stops new picks but keeps the ones shown. The BattyHost layout
  snapshot keeps both fields, so a restored Session is not re-picked.
  Save as Project starts from the picked color and symbol, like any
  displayed ones. Nothing here creates or edits a Project.
- **Two toggles.** With only the symbols toggle on, #0725 runs as before.
  With the new one on, `aiSymbolName` returns `nil` without a request, so
  a folder gets one model call, not two.
- **Logging.** Every decision logs one `notice` line, `settle pick <reason>
  session=<id>`, with no folder path or repository name, once per change of
  folder or reason in a Session. Reasons: `toggle-off`, `no-suggester`,
  `picked`, `multi-pane`, `project-session`, `pinned`, `declined`,
  `not-project`, `remembered`, `tried`, `moved`, `model-unavailable`,
  `no-change` (with the model's color, symbol, confidence and rule id) and
  `applied` (with the color and symbol). See them with
  `log show --last 5m --predicate 'category == "AppStateStore+SessionAppearance"'`.

## Bell summaries

`FoundationModelsNotificationSummarizer.summarize(message:tabTitle:sessionTitle:)`
sends the OSC 9 message, if there is one, plus the Tab and Session titles
in a plain `LanguageModelSession` with no tools. The instructions ask for
one short phrase ("build failed: 3 errors", "tests passed"), or `NONE`.

- `AppStateStore.scheduleSummarization` runs after a bell entry is recorded.
  The entry appears in the Bell Feed immediately with its raw message
  ("Bell" for a plain BEL character). The summary is filled in later
  through `BellFeedStore.updateSummary`.
- `NotificationSummary.sanitize` strips quotes and rejects `NONE`, empty
  text, text over 120 characters, and control characters.
- `BellFeedView` displays `entry.summary ?? entry.message`. The summary is
  **not** used in the macOS system notification, which has already been
  posted by the time the model replies.

See [`notifications.md`](notifications.md) for the rest of the bell
pipeline.

## Rules for new uses

Follow the existing pattern when adding a model-backed feature:

- **Put it behind a protocol** in BattyKit, with a `makeIfAvailable()`
  factory that returns `nil` before macOS 26. Keep
  `import FoundationModels` inside `#if canImport(FoundationModels)`.
- **Never throw to the caller.** Return `nil` for "no answer" and log the
  reason with the file's `Logger`.
- **Show the deterministic result first** and treat the model's answer as a
  later improvement. The UI must be correct if the model never answers.
- **Sanitize every result** before it reaches any state the UI reads.
  Small models return quotes, too many words, and `NONE` in its various
  spellings.
- **Only apply a result if nothing changed** since the request started,
  and never overwrite an explicit user choice.
- **Use a new `LanguageModelSession` per request** unless shared context is
  the goal.
- **Use tools to limit what the model can reach.** Accept only names from a
  list you built yourself. Check permissions without triggering TCC
  prompts. Cap how much of a file is read.
- **Gate it with a Settings toggle**, checked on every call.
- **Write results to observed state only from the completion of a `Task`
  started by an event**, never from view code. See
  [`swiftui-observation-rules.md`](swiftui-observation-rules.md).

## Testing

The model itself is never run in unit tests. The logic that doesn't depend
on it is kept separate so it can be tested on any machine:

- `SessionNameToolTests.swift`: `readExcerpt` (allow-list, path
  traversal, byte cap, UTF-8 truncation, binary files, directories,
  permissions, empty files), `listingLine`, and `SuggestedNameBox`.
- `AISessionNamingTests.swift`, `TabAutoNamingTests.swift`,
  `MultiWindowCWDNamingTests.swift`: Session and Tab naming against fake
  `SessionNameSuggesting` implementations, covering sanitization, the
  cache, cancellation, discarding stale results, and user renames.
- `AISessionSymbolTests.swift`, `SessionSymbolConfidenceTests.swift`:
  Session symbols against a fake `SessionSymbolSuggesting`, and the pure
  agreement gate, project signal and `SymbolChoice` mirror.
- `SessionAppearanceSettleTests.swift`, `SessionAppearancePickerTests.swift`,
  `GitRepositoryNameTests.swift`: the settle pick against a fake
  `SessionAppearanceSuggesting` and a `TestClock`, the pure color and
  symbol logic, the `ColorChoice` mirror, and the repository-name parser.
- `BellNotificationSummaryTests.swift`: `NotificationSummary.sanitize`,
  the prompt, the settings default, `BellFeedEntry` Codable, and the
  `AppStateStore` → `BellFeedStore.updateSummary` path, using fake
  summarizers.

They are in the test targets under `BattyKit/Tests/`.

To check real model behavior, watch the `SessionNameSuggester` and
`NotificationSummarizer` log categories in Console.app. Each request logs
its result and elapsed time.
