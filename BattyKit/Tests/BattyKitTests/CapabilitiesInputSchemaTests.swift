// CapabilitiesInputSchemaTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// Covers #0402: `batty capabilities --json`'s per-verb `inputSchema` and
/// `annotations`. The load-bearing property this whole file guards is the
/// **round trip** the issue asked for — every schema is checked against the
/// actual `@Option`/`@Flag`/`@Argument` surface of its command, via `Mirror`
/// on an instance built by ArgumentParser's own `.parse(_:)`, not against a
/// second hand-typed expectation that could drift the same way the schema
/// itself could. A `#expect(...)` that only checks a substring or a key's
/// mere presence would pass even if the schema were attached to the wrong
/// verb or malformed — see #0392's "contains" trap, cited in this issue's
/// own testing notes — so every assertion here decodes and compares exact
/// sets/structures.
///
/// **What the drift oracle catches and what it doesn't (round-1 review):**
/// `assertSchemaMatchesStoredProperties` below only compares property *keys*
/// — it would not have caught round-1's B1 (`direction` describing a
/// `--direction` flag that does not exist), because `direction` is a real
/// stored property with a real, correctly-named schema key; the bug was in
/// the schema's *shape* for that key, not its presence. `assertNamesAreInvocable`
/// closes that specific gap by checking every declared CLI spelling actually
/// appears in the command's own rendered `--help` text (N2's "cheap real
/// check"). Neither test proves a schema is fully correct — only that it is
/// not obviously wrong in these two dimensions.
struct CapabilitiesInputSchemaTests {

    // MARK: - Drift oracle: Mirror-based stored-property enumeration

    /// The Swift property name ArgumentParser exposes for each
    /// `@Option`/`@Flag`/`@Argument`-wrapped stored property of `instance`,
    /// found by reflecting its backing-storage properties (`_foo` holding an
    /// `Option<T>`/`Flag<T>`/`Argument<T>`) — the same shape
    /// `DumpHelpGenerator`'s internal `ArgumentSet` walk sees, reached here
    /// with only public `Mirror` reflection so this test needs no
    /// `@testable import ArgumentParser` and no dependency on ArgumentParser
    /// internals that could break across a version bump.
    private func wrappedPropertyNames(of instance: Any) -> Set<String> {
        Set(
            Mirror(reflecting: instance).children.compactMap { child -> String? in
                guard let label = child.label, label.hasPrefix("_") else { return nil }
                let typeName = String(describing: type(of: child.value))
                guard typeName.hasPrefix("Option<") || typeName.hasPrefix("Flag<") || typeName.hasPrefix("Argument<") else {
                    return nil
                }
                return String(label.dropFirst())
            }
        )
    }

    /// ArgumentParser's own camelCase → kebab-case conversion
    /// (`convertedToSnakeCase(separator: "-")`) for every property name this
    /// CLI actually uses (no acronyms, no consecutive capitals), so a plain
    /// per-character conversion is exact, not an approximation.
    private func kebabCase(_ propertyName: String) -> String {
        var result = ""
        for (index, character) in propertyName.enumerated() {
            if character.isUppercase {
                if index > 0 { result += "-" }
                result += character.lowercased()
            } else {
                result.append(character)
            }
        }
        return result
    }

    /// Asserts `schema`'s property keys are exactly the kebab-cased Swift
    /// property names Mirror finds on `instance` — this is the drift check:
    /// a flag added to a command's stored properties without a matching
    /// schema entry (or a schema entry for a flag that no longer exists)
    /// fails here, not silently. Does **not** check `cliKind`/`type`/
    /// `names`/`defaultValue`/per-property `required` — see
    /// `assertNamesAreInvocable` for the one further check this file adds.
    private func assertSchemaMatchesStoredProperties(_ instance: Any, schema: CapabilitiesInputSchemaPayload, sourceLocation: SourceLocation = #_sourceLocation) {
        let expected = Set(wrappedPropertyNames(of: instance).map(kebabCase))
        #expect(Set(schema.properties.keys) == expected, sourceLocation: sourceLocation)
    }

    /// N2 (round-1 review): for every declared property, every literal CLI
    /// spelling this schema claims — `names` for a plain option/flag,
    /// `enumValueNames`'s per-value spellings for a collapsed enum-flag
    /// property — must actually appear in `helpMessage`, the command's own
    /// rendered `--help` text. This is exactly the check that would have
    /// caught B1: `--direction` is not a real flag, so it does not appear in
    /// `pane split --help`, while `-h`/`--horizontal`/`-v`/`--vertical` do.
    private func assertNamesAreInvocable(_ schema: CapabilitiesInputSchemaPayload, helpMessage: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for (key, property) in schema.properties {
            if let enumValueNames = property.enumValueNames {
                #expect(property.names.isEmpty, "\(key): enum-flag property must not also carry plain `names`", sourceLocation: sourceLocation)
                #expect(!enumValueNames.isEmpty, "\(key): enumValueNames must not be empty", sourceLocation: sourceLocation)
                for (value, spellings) in enumValueNames {
                    #expect(!spellings.isEmpty, "\(key)=\(value): no spellings declared", sourceLocation: sourceLocation)
                    for spelling in spellings {
                        #expect(helpMessage.contains(spelling), "\(key)=\(value): spelling '\(spelling)' not found in --help text", sourceLocation: sourceLocation)
                    }
                }
            } else if property.cliKind == .positional {
                #expect(property.names.isEmpty, "\(key): positional argument must not carry `names`", sourceLocation: sourceLocation)
            } else {
                #expect(!property.names.isEmpty, "\(key): option/flag property has no `names`", sourceLocation: sourceLocation)
                for name in property.names {
                    #expect(helpMessage.contains(name), "\(key): spelling '\(name)' not found in --help text", sourceLocation: sourceLocation)
                }
            }
        }
    }

    // MARK: - Per-verb drift tests

    @Test func newSessionCommandSchemaMatchesStoredProperties() throws {
        let instance = try NewSessionCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: NewSessionCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(NewSessionCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn), helpMessage: NewSessionCommand.helpMessage(includeHidden: true))
    }

    @Test func terminalShowCommandSchemaMatchesStoredProperties() throws {
        assertSchemaMatchesStoredProperties(try TerminalShowCommand.parse(["t-1"]), schema: TerminalShowCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(TerminalShowCommand.capabilitiesInputSchema, helpMessage: TerminalShowCommand.helpMessage())
    }

    @Test func mcpCommandHasOnlyTheAllToolsFlag() throws {
        let instance = try MCPCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: MCPCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(MCPCommand.capabilitiesInputSchema, helpMessage: MCPCommand.helpMessage())
        #expect(Array(MCPCommand.capabilitiesInputSchema.properties.keys) == ["all-tools"])
    }

    @Test func agentInstallCommandSchemaMatchesStoredProperties() throws {
        let instance = try AgentInstallCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: AgentInstallCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(AgentInstallCommand.capabilitiesInputSchema, helpMessage: AgentInstallCommand.helpMessage())
    }

    @Test func agentContextCommandSchemaMatchesStoredProperties() throws {
        let instance = try AgentContextCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: AgentContextCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(AgentContextCommand.capabilitiesInputSchema, helpMessage: AgentContextCommand.helpMessage())
    }

    @Test func pingCommandHasNoParametersButOn() throws {
        let instance = try PingCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: PingCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        #expect(PingCommand.capabilitiesInputSchema.properties.isEmpty)
    }

    @Test func statusCommandSchemaMatchesStoredProperties() throws {
        let instance = try StatusCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: StatusCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(StatusCommand.capabilitiesInputSchema, helpMessage: StatusCommand.helpMessage())
    }

    @Test func listCommandSchemaMatchesStoredProperties() throws {
        let instance = try ListCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: ListCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(ListCommand.capabilitiesInputSchema, helpMessage: ListCommand.helpMessage())
    }

    @Test func sessionInfoCommandSchemaMatchesStoredProperties() throws {
        let instance = try SessionInfoCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: SessionInfoCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(SessionInfoCommand.capabilitiesInputSchema, helpMessage: SessionInfoCommand.helpMessage())
    }

    @Test func sessionFocusCommandSchemaMatchesStoredProperties() throws {
        let instance = try SessionFocusCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: SessionFocusCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(SessionFocusCommand.capabilitiesInputSchema, helpMessage: SessionFocusCommand.helpMessage())
    }

    @Test func sessionCloseCommandSchemaMatchesStoredProperties() throws {
        let instance = try SessionCloseCommand.parse(["--self"])
        assertSchemaMatchesStoredProperties(instance, schema: SessionCloseCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(SessionCloseCommand.capabilitiesInputSchema, helpMessage: SessionCloseCommand.helpMessage())
    }

    @Test func sessionRemindCommandSchemaMatchesStoredProperties() throws {
        let instance = try SessionRemindCommand.parse(["--cancel"])
        assertSchemaMatchesStoredProperties(instance, schema: SessionRemindCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(SessionRemindCommand.capabilitiesInputSchema, helpMessage: SessionRemindCommand.helpMessage())
    }

    private static let remoteFlagsOn = FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true)

    @Test func paneSplitCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneSplitCommand.parse([])
        let schema = PaneSplitCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        assertSchemaMatchesStoredProperties(instance, schema: schema)
        assertNamesAreInvocable(schema, helpMessage: PaneSplitCommand.helpMessage(includeHidden: true))
        assertNamesAreInvocable(PaneSplitCommand.capabilitiesInputSchema, helpMessage: PaneSplitCommand.helpMessage())
    }

    @Test(arguments: [
        FeatureFlags(sharedProjectImages: true),
        FeatureFlags(sharedProjectImages: true, remoteViews: true),
        FeatureFlags(sharedProjectImages: true, remoteTerminals: true),
    ])
    func paneSplitSchemaListsServerOnlyWithBothFlags(flags: FeatureFlags) throws {
        let off = PaneSplitCommand.capabilitiesInputSchema(flags: flags)
        #expect(off == PaneSplitCommand.baseInputSchema(flags: flags))
        #expect(off.properties["server"] == nil)
        #expect(!off.conflicts.contains { $0.parameter == "server" || ($0.parameters ?? []).contains("server") })

        let on = PaneSplitCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        let server = try #require(on.properties["server"])
        #expect(server.names == ["--server"])
        #expect(server.type == "string")
        #expect(on.conflicts.count == PaneSplitCommand.baseInputSchema(flags: Self.remoteFlagsOn).conflicts.count + 1)

        let verb = try #require(CapabilitiesCommand.verbs(flags: flags).first { $0.name == "pane split" })
        #expect(verb.inputSchema.properties["server"] == nil)
        let onVerb = try #require(CapabilitiesCommand.verbs(flags: Self.remoteFlagsOn).first { $0.name == "pane split" })
        #expect(onVerb.inputSchema.properties["server"] != nil)
    }

    @Test func storageIsListedOnlyWithItsFlag() throws {
        let on = FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true, storageView: true)
        func views(_ flags: FeatureFlags) throws -> [String] {
            try #require(PaneSplitCommand.capabilitiesInputSchema(flags: flags).properties["view"]?.enumValues)
        }
        #expect(try views(on).contains("storage"))
        #expect(try !views(Self.remoteFlagsOn).contains("storage"))
        #expect(throws: (any Error).self) { try PaneSplitCommand.parse(["--view", "storage"]) }
        #expect(makeProjectLayoutSchemaText(flags: on).contains(#""logs"|"storage", "tabs""#))
        #expect(makeProjectLayoutSchemaText(flags: Self.remoteFlagsOn).contains(#""logs", "tabs""#))
    }

    @Test func paneSplitViewEnumExcludesServer() throws {
        let view = try #require(PaneSplitCommand.capabilitiesInputSchema.properties["view"])
        #expect(!(view.enumValues ?? []).contains("server"))
        #expect(throws: (any Error).self) { try PaneSplitCommand.parse(["--view", "server"]) }
    }

    @Test func paneCloseCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneCloseCommand.parse(["--self"])
        assertSchemaMatchesStoredProperties(instance, schema: PaneCloseCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneCloseCommand.capabilitiesInputSchema, helpMessage: PaneCloseCommand.helpMessage())
    }

    @Test func paneFocusCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneFocusCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: PaneFocusCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneFocusCommand.capabilitiesInputSchema, helpMessage: PaneFocusCommand.helpMessage())
    }

    @Test func paneHideCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneHideCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: PaneHideCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneHideCommand.capabilitiesInputSchema, helpMessage: PaneHideCommand.helpMessage())
    }

    @Test func paneShowCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneShowCommand.parse(["00000000-0000-0000-0000-000000000000"])
        assertSchemaMatchesStoredProperties(instance, schema: PaneShowCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneShowCommand.capabilitiesInputSchema, helpMessage: PaneShowCommand.helpMessage())
    }

    @Test func tabFocusCommandSchemaMatchesStoredProperties() throws {
        let instance = try TabFocusCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: TabFocusCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(TabFocusCommand.capabilitiesInputSchema, helpMessage: TabFocusCommand.helpMessage())
    }

    @Test func tabNewCommandSchemaMatchesStoredProperties() throws {
        let instance = try TabNewCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: TabNewCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(TabNewCommand.capabilitiesInputSchema, helpMessage: TabNewCommand.helpMessage())
    }

    @Test func idCommandSchemaMatchesStoredProperties() throws {
        let instance = try IDCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: IDCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(IDCommand.capabilitiesInputSchema, helpMessage: IDCommand.helpMessage())
    }

    @Test func notifyCommandSchemaMatchesStoredProperties() throws {
        let instance = try NotifyCommand.parse(["--title", "x"])
        assertSchemaMatchesStoredProperties(instance, schema: NotifyCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(NotifyCommand.capabilitiesInputSchema, helpMessage: NotifyCommand.helpMessage())
    }

    @Test func capabilitiesCommandSchemaMatchesStoredProperties() throws {
        let instance = try CapabilitiesCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: CapabilitiesCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(CapabilitiesCommand.capabilitiesInputSchema, helpMessage: CapabilitiesCommand.helpMessage())
    }

    @Test func projectListCommandSchemaMatchesStoredProperties() throws {
        let instance = try ProjectListCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: ProjectListCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ProjectListCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn), helpMessage: ProjectListCommand.helpMessage(includeHidden: true))
    }

    @Test func projectOpenCommandSchemaMatchesStoredProperties() throws {
        let instance = try ProjectOpenCommand.parse(["Batty"])
        assertSchemaMatchesStoredProperties(instance, schema: ProjectOpenCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ProjectOpenCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn), helpMessage: ProjectOpenCommand.helpMessage(includeHidden: true))
        assertNamesAreInvocable(ProjectOpenCommand.capabilitiesInputSchema, helpMessage: ProjectOpenCommand.helpMessage())
        #expect(ProjectOpenCommand.capabilitiesInputSchema.properties["name"]?.required == true)
    }

    @Test func projectCreateCommandSchemaMatchesStoredProperties() throws {
        let instance = try ProjectCreateCommand.parse(["--name", "A", "--path", "/tmp"])
        let expected = wrappedPropertyNames(of: instance).union(wrappedPropertyNames(of: instance.options))
        let schema = ProjectCreateCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        #expect(Set(schema.properties.keys) == Set(expected.map(kebabCase)))
        assertNamesAreInvocable(schema, helpMessage: ProjectCreateCommand.helpMessage(includeHidden: true))
        assertNamesAreInvocable(ProjectCreateCommand.capabilitiesInputSchema, helpMessage: ProjectCreateCommand.helpMessage())
    }

    @Test func projectEditCommandSchemaMatchesStoredProperties() throws {
        let instance = try ProjectEditCommand.parse(["Demo", "--color", "red"])
        let expected = wrappedPropertyNames(of: instance).union(wrappedPropertyNames(of: instance.options))
        let schema = ProjectEditCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        #expect(Set(schema.properties.keys) == Set(expected.map(kebabCase)))
        assertNamesAreInvocable(schema, helpMessage: ProjectEditCommand.helpMessage(includeHidden: true))
        assertNamesAreInvocable(ProjectEditCommand.capabilitiesInputSchema, helpMessage: ProjectEditCommand.helpMessage())
        #expect(ProjectEditCommand.capabilitiesInputSchema.required == ["target"])
    }

    @Test func projectEditListsSharedConflict() {
        let edit = ProjectEditCommand.capabilitiesInputSchema
        #expect(edit.conflicts.contains { $0.kind == .mutuallyExclusive && $0.parameters == ["shared", "no-shared"] })
        #expect(edit.properties["shared"]?.cliKind == .flag && edit.properties["no-shared"]?.cliKind == .flag)
        let create = ProjectCreateCommand.capabilitiesInputSchema
        #expect(create.properties["shared"]?.cliKind == .flag)
        #expect(create.properties["no-shared"] == nil)
        #expect(!create.conflicts.contains { ($0.parameters ?? []).contains("shared") })
    }

    private static let projectRemoteKeys: Set<String> = ["remote", "remote-root", "opens-on", "no-remote"]

    @Test func projectCreateAndEditListRemoteOptionsOnlyWithTheFlag() throws {
        let off = FeatureFlags(sharedProjectImages: true, remoteViews: true)
        for schema in [ProjectCreateCommand.capabilitiesInputSchema(flags: off), ProjectEditCommand.capabilitiesInputSchema(flags: off)] {
            #expect(Set(schema.properties.keys).isDisjoint(with: Self.projectRemoteKeys))
            #expect(!schema.conflicts.contains { Self.projectRemoteKeys.contains($0.parameter ?? "") || !Set($0.parameters ?? []).isDisjoint(with: Self.projectRemoteKeys) })
        }
        #expect(ProjectCreateCommand.capabilitiesInputSchema(flags: off) == ProjectCreateCommand.capabilitiesInputSchema)
        #expect(ProjectEditCommand.capabilitiesInputSchema(flags: off) == ProjectEditCommand.capabilitiesInputSchema)
        let create = ProjectCreateCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        #expect(Set(create.properties.keys).intersection(Self.projectRemoteKeys) == ["remote", "remote-root", "opens-on"])
        let edit = ProjectEditCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        #expect(Set(edit.properties.keys).intersection(Self.projectRemoteKeys) == Self.projectRemoteKeys)
        #expect(edit.properties["opens-on"]?.enumValues == ["this-mac", "remote"])
        #expect(edit.properties["no-remote"]?.cliKind == .flag)
        for flags in [off, Self.remoteFlagsOn] {
            for name in ["project create", "project edit"] {
                let verb = try #require(CapabilitiesCommand.verbs(flags: flags).first { $0.name == name })
                #expect((verb.inputSchema.properties["remote"] != nil) == flags.listsRemoteCLI, "\(name)")
            }
        }
    }

    @Test func projectRemoteConflictsAreDeclared() {
        let create = ProjectCreateCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn).conflicts
        #expect(!create.contains { Self.projectRemoteKeys.contains($0.parameter ?? "") || !Set($0.parameters ?? []).isDisjoint(with: Self.projectRemoteKeys) }, "they save nothing")
        let edit = ProjectEditCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn).conflicts
        for key in ["remote", "remote-root", "opens-on"] {
            #expect(edit.contains { $0.kind == .mutuallyExclusive && $0.parameters == ["no-remote", key] })
            #expect(!edit.contains { $0.kind == .requires && $0.parameter == key })
        }
    }

    /// #0930 reversed #0911's decision 8: `project open` gains `server`.
    @Test func projectOpenSchemaAddsOnlyServerAndOnWithTheRemoteFlag() {
        let on = ProjectOpenCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        let off = ProjectOpenCommand.capabilitiesInputSchema
        #expect(Set(on.properties.keys).subtracting(off.properties.keys) == ["server", "on"])
        #expect(on.required == off.required && on.conflicts == off.conflicts)
        #expect(off.properties["server"] == nil)
        let list = ProjectListCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn)
        #expect(Set(list.properties.keys).subtracting(ProjectListCommand.capabilitiesInputSchema.properties.keys) == ["on"])
    }

    @Test func backgroundListCommandSchemaMatchesStoredProperties() throws {
        let instance = try BackgroundListCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: BackgroundListCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(BackgroundListCommand.capabilitiesInputSchema, helpMessage: BackgroundListCommand.helpMessage())
    }

    /// Every pair `validateCommon` rejects is a stated conflict, and every
    /// stated conflict is rejected by parsing.
    @Test func projectWriteConflictsCoverEveryValidateRule() throws {
        let values: [String: [String]] = [
            "color": ["--color", "red"], "color-hex": ["--color-hex", "#112233"], "symbol": ["--symbol", "web"],
            "symbol-name": ["--symbol-name", "star"], "theme": ["--theme", "X"], "theme-dark": ["--theme-dark", "X"],
            "theme-light": ["--theme-light", "X"], "no-theme": ["--no-theme"], "preset": ["--preset", "singlePane"],
            "layout": ["--layout", "-"], "layout-json": ["--layout-json", "{}"], "from-session": ["--from-session"],
            "background-set": ["--background-set", "S", "--background-image", "T"], "background-id": ["--background-id", "x"],
            "background-digest": ["--background-digest", "d"], "background-file": ["--background-file", "f"],
            "no-background": ["--no-background"], "opacity": ["--opacity", "10"], "terminal-opacity": ["--terminal-opacity", "10"],
            "session": ["--session", UUID().uuidString],
        ]
        let conflicts = ProjectEditCommand.capabilitiesInputSchema.conflicts
        for conflict in conflicts where conflict.kind == .mutuallyExclusive {
            let parameters = try #require(conflict.parameters)
            for (i, a) in parameters.enumerated() {
                for b in parameters[(i + 1)...] {
                    let arguments = ["Demo"] + (values[a] ?? []) + (values[b] ?? [])
                    #expect(throws: (any Error).self, "\(a) with \(b)") { _ = try ProjectEditCommand.parseAsRoot(arguments) }
                }
            }
        }
        for conflict in conflicts where conflict.kind == .requires {
            let parameter = try #require(conflict.parameter)
            let flags = parameter == "background-set" ? ["--background-set", "S"] : parameter == "background-image" ? ["--background-image", "T"] : (values[parameter] ?? [])
            #expect(throws: (any Error).self, "\(parameter) alone") { _ = try ProjectEditCommand.parseAsRoot(["Demo", "--color", "red"] + flags) }
        }
        #expect(conflicts.contains { $0.parameters == ["color", "color-hex"] })
        #expect(conflicts.contains { $0.parameter == "session" && $0.requiresParameter == "from-session" })
    }

    @Test func editArchetypeIsIdempotentAndNotDestructive() {
        let edit = CapabilitiesCommand.annotationsByArchetype["edit"]
        #expect(edit == .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false))
        #expect(CapabilitiesCommand.leafArchetypeByVerbPath["project edit"] == "edit")
        #expect(CapabilitiesCommand.leafArchetypeByVerbPath["project create"] == "new")
        #expect(CapabilitiesCommand.leafArchetypeByVerbPath["background list"] == "list")
    }

    @Test func presetEnumMatchesProjectVocabulary() {
        #expect(ProjectCreateCommand.capabilitiesInputSchema.properties["preset"]?.enumValues == ProjectVocabulary.presetNames)
        #expect(ProjectCreateCommand.capabilitiesInputSchema.properties["opacity"]?.maximum == 100)
    }

    // MARK: - Every leaf command conforms (parameter-roster analog of
    // #0384's verb-roster derivation)

    @Test func everyLeafCommandConformsToCapabilitiesDescribable() {
        // Mirrors CapabilitiesCommand.collectVerbs' own walk, so a future
        // command that forgets to declare its schema fails here, the same
        // way a verb missing from BattyCLI's tree would fail #0384's own
        // roster tests.
        func leafTypes(from type: ParsableCommand.Type) -> [ParsableCommand.Type] {
            guard type.configuration.shouldDisplay else { return [] }
            let subcommands = type.configuration.subcommands
            guard !subcommands.isEmpty else { return [type] }
            return subcommands.flatMap(leafTypes)
        }
        let leaves = BattyCLI.subcommands(for: .allOnForTests).flatMap(leafTypes)
        #expect(!leaves.isEmpty)
        for leaf in leaves {
            #expect(leaf is CapabilitiesDescribable.Type, "\(leaf) has no capabilitiesInputSchema")
        }
    }

    // MARK: - #0402's motivating gap: the five PaneContentKind values

    @Test func paneSplitViewListsLogsOnlyWithTheFlag() throws {
        let off = PaneSplitCommand.capabilitiesInputSchema(flags: FeatureFlags(sharedProjectImages: false))
        let on = PaneSplitCommand.capabilitiesInputSchema(flags: FeatureFlags(sharedProjectImages: false, remoteViews: true))
        #expect(!(try #require(off.properties["view"]).enumValues ?? []).contains("logs"))
        #expect((try #require(on.properties["view"]).enumValues ?? []).contains("logs"))
        let unique = try #require(on.conflicts.first { $0.parameter == "unique" })
        #expect(unique.allowedValues?.contains("logs") == true)
        #expect(PaneSplitCommand.capabilitiesInputSchema.properties["view"]!.enumValues!.contains("logs"))
    }

    @Test func paneSplitListsPredicateAndLevelOnlyWithTheFlag() throws {
        let offFlags = FeatureFlags(sharedProjectImages: true)
        let onFlags = FeatureFlags(sharedProjectImages: true, remoteViews: true)
        let off = PaneSplitCommand.baseInputSchema(flags: offFlags)
        #expect(off.properties["predicate"] == nil)
        #expect(off.properties["level"] == nil)
        #expect(!off.conflicts.contains { $0.parameter == "predicate" || $0.parameter == "level" || $0.requiresParameter == "predicate" })

        let on = PaneSplitCommand.baseInputSchema(flags: onFlags)
        let predicate = try #require(on.properties["predicate"])
        #expect(predicate.names == ["--predicate"])
        #expect(predicate.type == "string")
        let level = try #require(on.properties["level"])
        #expect(level.names == ["--level"])
        #expect(level.enumValues == LogsQueryLevel.allCases.map(\.rawValue))
        #expect(level.defaultValue == "default")
        let predicateRule = try #require(on.conflicts.first { $0.parameter == "predicate" })
        #expect(predicateRule.kind == .requires)
        #expect(predicateRule.requiresParameter == "view")
        #expect(predicateRule.allowedValues == ["logs"])
        #expect(predicateRule.allowsOmission == false)
        let levelRule = try #require(on.conflicts.first { $0.parameter == "level" })
        #expect(levelRule.kind == .requires)
        #expect(levelRule.requiresParameter == "predicate")
        #expect(levelRule.allowedValues == nil)
        #expect(levelRule.allowsOmission == false)

        let offVerb = try #require(CapabilitiesCommand.verbs(flags: offFlags).first { $0.name == "pane split" })
        #expect(offVerb.inputSchema.properties["predicate"] == nil)
        let onVerb = try #require(CapabilitiesCommand.verbs(flags: onFlags).first { $0.name == "pane split" })
        #expect(onVerb.inputSchema.properties["predicate"] != nil)
        #expect(onVerb.inputSchema.properties["level"] != nil)
    }

    @Test func viewParameterEnumMatchesPaneContentKindAllCases() throws {
        let view = try #require(PaneSplitCommand.capabilitiesInputSchema.properties["view"])
        #expect(view.enumValues == PaneContentKind.paneSplitKinds(flags: .current).map(\.rawValue))
        #expect(view.enumValues?.contains("git-status") == true)
        #expect(view.enumValues?.contains("process-status") == true)
        #expect(view.enumValues?.contains("lm-studio-dashboard") == true)
        #expect(view.enumValues?.contains("system-metrics") == true)
        #expect(view.defaultValue == "terminal")
        #expect(view.names == ["--view"])
    }

    @Test func directionParameterEnumMatchesSplitDirectionFlagAllCases() throws {
        let direction = try #require(PaneSplitCommand.capabilitiesInputSchema.properties["direction"])
        #expect(direction.enumValues == ["horizontal", "vertical"])
    }

    // B1 (round-1 review): `direction` is a real, callable parameter — this
    // is the specific regression test for "a `--direction` flag that does
    // not exist". `assertNamesAreInvocable` (exercised for every command
    // above) also covers this, but this test states the exact expected
    // shape so a future reader does not have to reconstruct it from a
    // generic helper's failure message.
    @Test func directionHasNoPhantomFlagAndRealPerValueSpellings() throws {
        let direction = try #require(PaneSplitCommand.capabilitiesInputSchema.properties["direction"])
        #expect(direction.names.isEmpty, "direction must not claim a --direction flag that does not exist")
        let spellings = try #require(direction.enumValueNames)
        #expect(spellings["horizontal"] == ["-h", "--horizontal"])
        #expect(spellings["vertical"] == ["-v", "--vertical"])
        let helpMessage = PaneSplitCommand.helpMessage()
        #expect(!helpMessage.contains("--direction"), "there really is no --direction flag")
        for spelling in (spellings["horizontal"] ?? []) + (spellings["vertical"] ?? []) {
            #expect(helpMessage.contains(spelling))
        }
    }

    @Test func listScopeParameterEnumMatchesScopeAllCases() throws {
        let scope = try #require(ListCommand.capabilitiesInputSchema.properties["scope"])
        #expect(scope.enumValues == ["sessions", "panes", "tabs"])
    }

    @Test func pidHasAMinimumOfOneMatchingTheRuntimeCheck() throws {
        // N5 (round-1 review): `PaneCommand.swift` rejects `--pid <= 0`
        // client-side before any XPC round trip; the schema should say so
        // too, not just describe `pid` as an unconstrained integer.
        let pid = try #require(PaneSplitCommand.capabilitiesInputSchema.properties["pid"])
        #expect(pid.minimum == 1)
    }

    // MARK: - The four PaneCommand.swift conflicts (#0402 Gap 2)

    @Test func paneSplitServerConflictsWithBothFlags() throws {
        let conflicts = PaneSplitCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn).conflicts
        #expect(conflicts.count == 11)
        let server = try #require(conflicts.first { $0.parameter == "server" })
        #expect(server.kind == .requires)
        #expect(server.requiresParameter == "view")
        #expect(Set(server.allowedValues ?? []) == ["git-status", "process-status", "system-metrics", "logs"])
        #expect(server.allowsOmission == false)
        // `--pid` pins a process on the server (#0873).
        #expect(!conflicts.contains { $0.kind == .mutuallyExclusive && ($0.parameters ?? []).contains("server") })
    }

    @Test func paneSplitConflictsCoverEveryImperativeRule() throws {
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        #expect(prod.remoteTerminals && prod.remoteViews && !prod.sharedProjectImages)
        for conflicts in [PaneSplitCommand.capabilitiesInputSchema(flags: prod).conflicts, PaneSplitCommand.capabilitiesInputSchema(flags: .current).conflicts] {
            #expect(conflicts.count == 11)
            let byParameter = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.parameter, $0) })
            try Self.expectBaseImperativeRules(byParameter, uniqueKinds: ["git-status", "process-status", "lm-studio-dashboard", "system-metrics", "logs"])

            let server = try #require(byParameter["server"])
            #expect(server.kind == .requires)
            #expect(server.requiresParameter == "view")
            #expect(Set(server.allowedValues ?? []) == ["git-status", "process-status", "system-metrics", "logs"])
            #expect(server.allowsOmission == false)

            let predicate = try #require(byParameter["predicate"])
            #expect(predicate.kind == .requires)
            #expect(predicate.requiresParameter == "view")
            #expect(predicate.allowedValues == ["logs"])
            #expect(predicate.allowsOmission == false)

            let level = try #require(byParameter["level"])
            #expect(level.kind == .requires)
            #expect(level.requiresParameter == "predicate")
            #expect(level.allowedValues == nil)
            #expect(level.allowsOmission == false)

            for conflict in conflicts {
                #expect(!conflict.description.isEmpty)
            }
        }
    }

    @Test func paneSplitConflictsWithRemoteViewsOffLeaveOutLogsRules() throws {
        let conflicts = PaneSplitCommand.capabilitiesInputSchema(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true)).conflicts
        #expect(conflicts.count == 8)
        let byParameter = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.parameter, $0) })
        try Self.expectBaseImperativeRules(byParameter, uniqueKinds: ["git-status", "process-status", "lm-studio-dashboard", "system-metrics"])
        #expect(byParameter["server"] == nil)
        #expect(byParameter["predicate"] == nil)
        #expect(byParameter["level"] == nil)
        for conflict in conflicts {
            #expect(!conflict.description.isEmpty)
        }
    }

    private static func expectBaseImperativeRules(_ byParameter: [String?: CapabilitiesConstraintPayload], uniqueKinds: Set<String>) throws {
        let unique = try #require(byParameter["unique"])
        #expect(unique.kind == .requires)
        #expect(unique.requiresParameter == "view")
        #expect(Set(unique.allowedValues ?? []) == uniqueKinds)
        #expect(unique.allowsOmission == false)

        let command = try #require(byParameter["command"])
        #expect(command.kind == .requires)
        #expect(command.requiresParameter == "view")
        #expect(command.allowedValues == ["terminal"])
        #expect(command.allowsOmission == true)

        let cwd = try #require(byParameter["cwd"])
        #expect(cwd.kind == .requires)
        #expect(cwd.requiresParameter == "view")
        #expect(cwd.allowedValues == ["terminal"])
        #expect(cwd.allowsOmission == true)

        let pid = try #require(byParameter["pid"])
        #expect(pid.kind == .requires)
        #expect(pid.allowedValues == ["process-status"])
        #expect(pid.allowsOmission == false)

        let path = try #require(byParameter["path"])
        #expect(path.kind == .requires)
        #expect(path.allowedValues == ["git-status"])
        #expect(path.allowsOmission == false)

        let wait = try #require(byParameter["wait"])
        #expect(wait.requiresParameter == "command")
        #expect(wait.allowedValues == nil)
        #expect(wait.allowsOmission == false)

        let timeout = try #require(byParameter["timeout"])
        #expect(timeout.requiresParameter == "wait")
        #expect(timeout.allowedValues == ["true"])
        #expect(timeout.allowsOmission == false)

        let notify = try #require(byParameter["notify"])
        #expect(notify.requiresParameter == "command")
        #expect(notify.allowsOmission == false)
    }

    @Test func tabNewConflictsTieTimeoutToWaitAndWaitToCommand() throws {
        let conflicts = TabNewCommand.capabilitiesInputSchema.conflicts
        let byParameter = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.parameter, $0) })
        #expect(conflicts.count == 3)
        #expect(byParameter["notify"]?.requiresParameter == "command")
        #expect(byParameter["wait"]?.requiresParameter == "command")
        #expect(byParameter["timeout"]?.requiresParameter == "wait")
        #expect(byParameter["timeout"]?.allowedValues == ["true"])
    }

    // B2 (round-1 review): `command` is the one rule among the four where
    // omitting `--view` is legal — encoding it identically to the other
    // three (all `allowsOmission: false`) would misdescribe the most common
    // non-default invocation, `batty pane split -c "npm test"` (no `--view`
    // at all, `docs/batty-cli-agent-workflows.md:102`), as a violation.
    // `cwd` (#0707) is terminal-only too, so omitting `--view` is legal.
    @Test func onlyCommandAndCwdAllowOmittingView() throws {
        let conflicts = PaneSplitCommand.capabilitiesInputSchema.conflicts
        let byParameter = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.parameter, $0) })
        for (parameter, constraint) in byParameter {
            let expected = (parameter == "command" || parameter == "cwd")
            #expect(constraint.allowsOmission == expected, "\(parameter ?? "?").allowsOmission should be \(expected)")
        }
    }

    @Test func newSessionMutualExclusionMatchesValidateLogic() throws {
        let conflicts = NewSessionCommand.capabilitiesInputSchema.conflicts
        #expect(conflicts.count == 1)
        let conflict = try #require(conflicts.first)
        #expect(conflict.kind == .mutuallyExclusive)
        #expect(Set(conflict.parameters ?? []) == ["json", "no-wait"])
    }

    @Test func constraintPayloadOmitsInapplicableFieldsWhenEncoded() throws {
        // A `.mutuallyExclusive` constraint has no `parameter`/`requiresParameter`
        // /`allowedValues`/`allowsOmission` — Swift's synthesized `Encodable`
        // uses `encodeIfPresent` for `Optional` properties, so those keys
        // must be entirely absent from the JSON, not present as explicit
        // `null`.
        let constraint = CapabilitiesConstraintPayload.mutuallyExclusive(["json", "no-wait"], description: "x")
        let data = try JSONEncoder().encode(constraint)
        let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(raw.keys) == ["kind", "parameters", "description"])
    }

    @Test func constraintDescriptionsDedupeInOrderAndSkipHidden() {
        let schema = CapabilitiesInputSchemaPayload(conflicts: [
            .mutuallyExclusive(["a", "b"], description: "first"),
            .mutuallyExclusive(["json", "c"], description: "names json"),
            .mutuallyExclusive(["a", "c"], description: "first"),
            .requires(parameter: "d", requiresParameter: "json", allowedValues: nil, allowsOmission: false, description: "requires json"),
            .exactlyOne(["b", "c"], description: "second"),
            .mutuallyExclusive(["b", "d"], description: "second"),
        ])
        #expect(schema.constraintDescriptions(excluding: ["json"]) == ["first", "second"])
        #expect(schema.constraintDescriptions() == ["first", "names json", "requires json", "second"])
    }

    @Test func serverControlPaneIsDeprecatedButStillParses() throws {
        let args = ["--port", "1", "--pane", UUID().uuidString]
        _ = try ServerStopCommand.parse(args)
        _ = try ServerRestartCommand.parse(args)
        _ = try ServerUnshareCommand.parse(args)
        _ = try ServerTailnetCommand.parse(args)
        for schema in [ServerStopCommand.capabilitiesInputSchema, ServerRestartCommand.capabilitiesInputSchema, ServerUnshareCommand.capabilitiesInputSchema, ServerTailnetCommand.capabilitiesInputSchema] {
            #expect(schema.properties["pane"]?.deprecated == true)
        }
    }

    @Test func deprecatedIsOmittedWhenNilAndABooleanWhenSet() throws {
        let plain = CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "x", required: false)
        let plainRaw = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(plain)) as? [String: Any])
        #expect(plainRaw["deprecated"] == nil)
        let deprecated = CapabilitiesPropertyPayload(cliKind: .option, names: ["--pane"], type: "string", description: "x", required: false, deprecated: true)
        let deprecatedRaw = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(deprecated)) as? [String: Any])
        #expect(deprecatedRaw["deprecated"] as? Bool == true)
    }

    // MARK: - Annotations coverage (leaf-archetype opt-in table, N4)

    /// N4 (round-1 review): the coverage table is keyed by **full verb
    /// path**, not leaf name, and joined the same way `collectVerbs`
    /// joins one — so a hypothetical new `tab close` is a brand-new,
    /// unrecognized key, never a silent match against `pane close`'s or
    /// `session close`'s `"close"` entry.
    private func shippedVerbPaths(flags: FeatureFlags) -> Set<String> {
        func verbPaths(from type: ParsableCommand.Type, prefix: [String]) -> [String] {
            let config = type.configuration
            guard config.shouldDisplay else { return [] }
            let name = config.commandName ?? String(describing: type)
            let path = prefix + [name]
            guard !config.subcommands.isEmpty else { return [path.joined(separator: " ")] }
            return config.subcommands.flatMap { verbPaths(from: $0, prefix: path) }
        }
        return Set(BattyCLI.subcommands(for: flags).flatMap { verbPaths(from: $0, prefix: []) })
    }

    /// The table matches the shipped tree exactly, so a verb can neither go
    /// unclassified nor linger in the table after it is removed.
    @Test func leafArchetypeByVerbPathCoversExactlyTheShippedVerbPaths() {
        let keys = Set(CapabilitiesCommand.leafArchetypeByVerbPath.keys)
        // The remote verbs are listed only with `remoteTerminals` (#0834).
        #expect(keys == shippedVerbPaths(flags: MCPToolGroupsTests.remoteOn))
    }

    @Test func everyArchetypeLeafArchetypeByVerbPathPointsAtExists() {
        for (verbPath, archetype) in CapabilitiesCommand.leafArchetypeByVerbPath {
            #expect(CapabilitiesCommand.annotationsByArchetype[archetype] != nil, "\(verbPath) points at unknown archetype \(archetype)")
        }
    }

    // N4 mutation-in-miniature, kept as a permanent regression test: a verb
    // path that merely *ends* in a known archetype name must not be
    // silently classified by it.
    @Test func anUnregisteredVerbPathIsNotSilentlyClassified() {
        #expect(CapabilitiesCommand.leafArchetypeByVerbPath["tab detach"] == nil)
        #expect(CapabilitiesCommand.annotations(forVerbPath: "tab detach") == .worstCaseDefault)
    }

    @Test func readOnlyVerbsAreNeverAlsoDestructive() {
        // MCP's own constraint: a read-only tool is never destructive.
        for annotations in CapabilitiesCommand.annotationsByArchetype.values where annotations.readOnlyHint {
            #expect(!annotations.destructiveHint)
        }
    }

    @Test func closeIsDestructiveAndNotIdempotent() throws {
        let close = try #require(CapabilitiesCommand.annotationsByArchetype["close"])
        #expect(close.destructiveHint)
        #expect(!close.idempotentHint)
        #expect(!close.readOnlyHint)
    }

    @Test func hideAndShowAreIdempotent() throws {
        let hide = try #require(CapabilitiesCommand.annotationsByArchetype["hide"])
        let show = try #require(CapabilitiesCommand.annotationsByArchetype["show"])
        #expect(hide.idempotentHint)
        #expect(show.idempotentHint)
    }

    @Test func splitIsNotIdempotentAtTheVerbLevel() throws {
        // Worst-case default: only `--unique` narrows this, and MCP's own
        // hints are static per-tool, not conditional on arguments.
        let split = try #require(CapabilitiesCommand.annotationsByArchetype["split"])
        #expect(!split.idempotentHint)
    }

    @Test func everyVerbAnnotationsRoundTrip() throws {
        for verb in CapabilitiesCommand.verbs(flags: .allOnForTests) {
            let data = try JSONEncoder().encode(verb.annotations)
            let decoded = try JSONDecoder().decode(CapabilitiesAnnotationsPayload.self, from: data)
            #expect(decoded == verb.annotations)
        }
    }

    // MARK: - Full-payload structural checks

    @Test func jsonSchemaDialectIsThe2020_12Draft() {
        #expect(CapabilitiesCommand.buildPayload().jsonSchemaDialect == "https://json-schema.org/draft/2020-12/schema")
    }

    @Test func everyVerbInputSchemaHasTypeObject() {
        for verb in CapabilitiesCommand.verbs(flags: .allOnForTests) {
            #expect(verb.inputSchema.type == "object")
        }
    }

    @Test func everyRequiredParameterAcrossAllVerbsIsDeclaredInItsSchemasRequiredArray() {
        // The full roster's only three truly-required parameters: `notify
        // --title`, `pane show <id>` and `project open <name>` —
        // everything else is optional or defaulted, matching each
        // command's own Swift type (Optional or a default expression).
        //
        // #0511: `project open`'s `name` used to be declared `required:
        // true` on the property and absent from the object-level array, so
        // the standard field a schema validator actually reads said the
        // verb had no required parameters at all.
        let notify = CapabilitiesCommand.verbs(flags: .allOnForTests).first { $0.name == "notify" }
        #expect(notify?.inputSchema.required == ["title"])
        let paneShow = CapabilitiesCommand.verbs(flags: .allOnForTests).first { $0.name == "pane show" }
        #expect(paneShow?.inputSchema.required == ["id"])
        let projectOpen = CapabilitiesCommand.verbs(flags: .allOnForTests).first { $0.name == "project open" }
        #expect(projectOpen?.inputSchema.required == ["name"])
    }

    /// #0511's general form: the per-property `cliRequired` flag and the
    /// object-level `required` array must agree for every verb, so an
    /// agent reading the standard array and an agent reading the CLI hint
    /// never disagree about what is mandatory. The pre-#0511 `project
    /// open` drift is the reason this exists as a roster-wide check rather
    /// than one more hand-written case.
    @Test func everyVerbsRequiredArrayMatchesItsPerPropertyFlags() {
        for verb in CapabilitiesCommand.verbs(flags: .allOnForTests) {
            let flagged = verb.inputSchema.properties.filter(\.value.required).keys.sorted()
            #expect(
                verb.inputSchema.required.sorted() == flagged,
                "\(verb.name): required array \(verb.inputSchema.required.sorted()) != cliRequired properties \(flagged)"
            )
        }
    }

    /// #0511: `properties` values are themselves JSON Schemas, so they must
    /// not carry a reserved keyword with a non-conforming type. `required`
    /// is the one that bit — a boolean where the dialect demands an array
    /// of property names. Encoding and checking the real key set is what
    /// catches a reintroduction; asserting on the Swift property name would
    /// not, because the Swift name is still `required`.
    @Test func noPropertySubschemaUsesAReservedJSONSchemaKeywordWithTheWrongType() throws {
        let reserved: Set<String> = ["required", "properties", "items", "allOf", "anyOf", "oneOf", "$ref"]
        for verb in CapabilitiesCommand.verbs(flags: .allOnForTests) {
            for (name, property) in verb.inputSchema.properties {
                let data = try JSONEncoder().encode(property)
                let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                let collisions = Set(object.keys).intersection(reserved)
                #expect(collisions.isEmpty, "\(verb.name).\(name) emits reserved keyword(s) \(collisions.sorted())")
            }
        }
    }

    // N1 (round-1 review): decode and compare exact values instead of a
    // `.contains(...)` substring check, which would pass even if
    // `properties.view.enum` were empty (`"git-status"` also appears inside
    // `conflicts[].allowedValues`).
    @Test func paneSplitSampleShapeForAnAgent() throws {
        let verb = try #require(CapabilitiesCommand.verbs(flags: .allOnForTests).first { $0.name == "pane split" })
        let view = try #require(verb.inputSchema.properties["view"])
        #expect(view.enumValues == ["terminal", "git-status", "process-status", "lm-studio-dashboard", "system-metrics"])
        let direction = try #require(verb.inputSchema.properties["direction"])
        #expect(direction.enumValueNames?["horizontal"] == ["-h", "--horizontal"])
        // Rendered anyway, for a human reading test output to see the exact
        // shape #0402 produces for its own motivating case.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        _ = try encoder.encode(verb)
    }
}

extension FeatureFlags {
    /// Every flag on, so tree-walking tests cover flagged verbs; `.current`
    /// is off under `swift test`.
    static let allOnForTests = FeatureFlags(sharedProjectImages: true)
}

struct ServerCapabilitiesTests {
    private let serverVerbs: Set<String> = ["server start", "server share", "server serve", "server list", "server stop", "server restart", "server unshare", "server tailnet", "server wait"]

    @Test func serverVerbsHaveFullInputSchemas() throws {
        for name in serverVerbs {
            let verb = try #require(CapabilitiesCommand.verbs(flags: .allOnForTests).first { $0.name == name })
            #expect(!verb.inputSchema.properties.isEmpty, "\(name) has no inputSchema")
        }
        #expect(ServerStartCommand.capabilitiesInputSchema.required.sorted() == ["command", "port"])
    }

    @Test func noServerPreviewVerbOrTool() {
        #expect(!CapabilitiesCommand.verbs(flags: .allOnForTests).contains { $0.name == "server preview" })
        let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: .allOnForTests))
        #expect(!catalog.tools.contains { $0.name == "server_preview" })
    }

    @Test func serveHasAFullInputSchema() throws {
        let schema = ServerServeCommand.capabilitiesInputSchema
        #expect(Set(schema.properties.keys) == ["dir", "port", "open", "tailnet", "no-inject", "engine", "split", "pane", "no-process-view", "wait", "timeout", "json"])
        #expect(schema.properties["engine"]?.enumValues == ["builtin", "photon"])
        #expect(schema.required.isEmpty)
    }

    @Test func serverWaitVerbsShareTheWaitProperty() throws {
        let start = try #require(ServerStartCommand.capabilitiesInputSchema.properties["wait"])
        #expect(ServerShareCommand.capabilitiesInputSchema.properties["wait"] == start)
        #expect(ServerServeCommand.capabilitiesInputSchema.properties["wait"] == start)
        #expect(ServerRestartCommand.capabilitiesInputSchema.properties["wait"] == start)
        #expect(start.description.contains("(9)"))
        #expect(start.description.contains("(10)"))
    }
}

extension CapabilitiesInputSchemaTests {
    @Test func serverStartCommandSchemaMatchesStoredProperties() throws {
        let instance = try ServerStartCommand.parse(["--port", "1", "--", "x"])
        assertSchemaMatchesStoredProperties(instance, schema: ServerStartCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerStartCommand.capabilitiesInputSchema, helpMessage: ServerStartCommand.helpMessage())
    }

    @Test func serverShareCommandSchemaMatchesStoredProperties() throws {
        let instance = try ServerShareCommand.parse(["--port", "1"])
        assertSchemaMatchesStoredProperties(instance, schema: ServerShareCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerShareCommand.capabilitiesInputSchema, helpMessage: ServerShareCommand.helpMessage())
    }

    @Test func serverListAndUnshareSchemasMatchStoredProperties() throws {
        assertSchemaMatchesStoredProperties(try ServerListCommand.parse([]), schema: ServerListCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerListCommand.capabilitiesInputSchema, helpMessage: ServerListCommand.helpMessage())
        assertSchemaMatchesStoredProperties(try ServerUnshareCommand.parse(["--port", "1"]), schema: ServerUnshareCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerUnshareCommand.capabilitiesInputSchema, helpMessage: ServerUnshareCommand.helpMessage())
    }

    @Test func serverTailnetCommandSchemaMatchesStoredProperties() throws {
        assertSchemaMatchesStoredProperties(try ServerTailnetCommand.parse(["--port", "1"]), schema: ServerTailnetCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerTailnetCommand.capabilitiesInputSchema, helpMessage: ServerTailnetCommand.helpMessage())
    }

    @Test func serverServeCommandSchemaMatchesStoredProperties() throws {
        assertSchemaMatchesStoredProperties(try ServerServeCommand.parse([]), schema: ServerServeCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerServeCommand.capabilitiesInputSchema, helpMessage: ServerServeCommand.helpMessage())
    }

    @Test func serverStopAndRestartSchemasMatchStoredProperties() throws {
        assertSchemaMatchesStoredProperties(try ServerStopCommand.parse(["--port", "1"]), schema: ServerStopCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerStopCommand.capabilitiesInputSchema, helpMessage: ServerStopCommand.helpMessage())
        assertSchemaMatchesStoredProperties(try ServerRestartCommand.parse(["--port", "1"]), schema: ServerRestartCommand.capabilitiesInputSchema(flags: Self.remoteFlagsOn))
        assertNamesAreInvocable(ServerRestartCommand.capabilitiesInputSchema, helpMessage: ServerRestartCommand.helpMessage())
    }

    // MARK: - Bell and mute (#0704)

    @Test func paneWaitCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneWaitCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: PaneWaitCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneWaitCommand.capabilitiesInputSchema, helpMessage: PaneWaitCommand.helpMessage())
    }

    @Test func paneStateCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneStateCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: PaneStateCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneStateCommand.capabilitiesInputSchema, helpMessage: PaneStateCommand.helpMessage())
    }

    @Test func paneWaitAndPaneStateAreReadOnly() {
        for path in ["pane wait", "pane state"] {
            let annotations = CapabilitiesCommand.annotations(forVerbPath: path)
            #expect(annotations.readOnlyHint == true, "\(path)")
            #expect(annotations.destructiveHint == false, "\(path)")
            #expect(annotations.openWorldHint == false, "\(path)")
        }
    }

    @Test func paneOutputCommandSchemaMatchesStoredProperties() throws {
        let instance = try PaneOutputCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: PaneOutputCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(PaneOutputCommand.capabilitiesInputSchema, helpMessage: PaneOutputCommand.helpMessage())
    }

    @Test func paneOutputIsReadOnly() {
        let annotations = CapabilitiesCommand.annotations(forVerbPath: "pane output")
        #expect(annotations.readOnlyHint == true)
        #expect(annotations.destructiveHint == false)
        #expect(annotations.openWorldHint == false)
    }

    @Test func paneOutputTailIsBounded() throws {
        let tail = try #require(PaneOutputCommand.capabilitiesInputSchema.properties["tail"])
        #expect(tail.type == "integer")
        #expect(tail.minimum == 1)
        #expect(tail.maximum == 1000)
        #expect(tail.defaultValue == "100")
    }

    @Test func bellListCommandSchemaMatchesStoredProperties() throws {
        let instance = try BellListCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: BellListCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(BellListCommand.capabilitiesInputSchema, helpMessage: BellListCommand.helpMessage())
    }

    @Test func bellClearCommandSchemaMatchesStoredProperties() throws {
        let instance = try BellClearCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: BellClearCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(BellClearCommand.capabilitiesInputSchema, helpMessage: BellClearCommand.helpMessage())
    }

    @Test func bellJumpCommandSchemaMatchesStoredProperties() throws {
        let instance = try BellJumpCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: BellJumpCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(BellJumpCommand.capabilitiesInputSchema, helpMessage: BellJumpCommand.helpMessage())
    }

    @Test func sessionMuteCommandSchemaMatchesStoredProperties() throws {
        let instance = try SessionMuteCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: SessionMuteCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(SessionMuteCommand.capabilitiesInputSchema, helpMessage: SessionMuteCommand.helpMessage())
    }

    @Test func sessionUnmuteCommandSchemaMatchesStoredProperties() throws {
        let instance = try SessionUnmuteCommand.parse([])
        assertSchemaMatchesStoredProperties(instance, schema: SessionUnmuteCommand.capabilitiesInputSchema)
        assertNamesAreInvocable(SessionUnmuteCommand.capabilitiesInputSchema, helpMessage: SessionUnmuteCommand.helpMessage())
    }

    @Test func bellListIsReadOnly() throws {
        #expect(CapabilitiesCommand.annotations(forVerbPath: "bell list").readOnlyHint)
    }

    @Test func bellClearIsIdempotentAndNotDestructive() {
        #expect(CapabilitiesCommand.annotations(forVerbPath: "bell clear") == .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false))
    }

    @Test func bellJumpIsNotIdempotent() {
        #expect(CapabilitiesCommand.annotations(forVerbPath: "bell jump") == .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false))
    }

    @Test func sessionMuteIsIdempotent() {
        let mute = CapabilitiesAnnotationsPayload(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        #expect(CapabilitiesCommand.annotations(forVerbPath: "session mute") == mute)
        #expect(CapabilitiesCommand.annotations(forVerbPath: "session unmute") == mute)
    }

    @Test func bellClearConflictsMatchValidate() throws {
        let values: [String: [String]] = ["session": ["--session", UUID().uuidString], "tab": ["--tab", UUID().uuidString], "all": ["--all"]]
        let conflicts = BellClearCommand.capabilitiesInputSchema.conflicts
        #expect(conflicts.count == 1)
        for conflict in conflicts {
            let parameters = try #require(conflict.parameters)
            #expect(Set(parameters) == Set(values.keys))
            for (i, a) in parameters.enumerated() {
                for b in parameters[(i + 1)...] {
                    #expect(throws: (any Error).self) { try BellClearCommand.parse((values[a] ?? []) + (values[b] ?? [])) }
                }
            }
        }
    }
}
