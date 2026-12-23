// ProjectWriteCommand.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation

/// The layout document, for `--help` and the capabilities descriptions.
nonisolated let projectLayoutSchemaText = """
A layout is JSON: {"preset": NAME, "panes": [PANE...], "focusedPane": N} \
fills a preset's slots in order (no "panes": all terminals), or \
{"root": NODE} gives a tree; NODE is a PANE or {"split": "horizontal"|"vertical", \
"children": [NODE, NODE...]}. A PANE is {"kind": "terminal"|"git-status"|"process-status"|"system-metrics"|"lm-studio-dashboard"|"logs", \
"tabs": [TAB...] (terminal only), "repository": DIR (git-status only), \
"predicate", "level" (logs), \
"background": BG, "hidden": BOOL, "activeTab": N}. A TAB is {"title", "cwd" (relative to the \
Project root), "command", "background": BG}. A BG is one of {"id": URL from `batty background list`}, \
{"set": SET, "image": TITLE}, {"digest": D (My Images)} or {"file": PATH (relative to cwd)}, \
plus "opacity" and "terminalOpacity" in percent. Unknown keys are errors.
"""

/// The options `project create` and `project edit` share.
struct ProjectWriteOptions: ParsableArguments {
    @Option(name: .long, help: "The Project's name. Names are unique, ignoring case.")
    var name: String?

    @Option(name: .long, help: "The Project's root folder on this Mac. It doesn't have to exist yet. A relative path is resolved against the current folder. A Project with a remote needs none.")
    var path: String?

    @Option(name: .long, help: "A palette color.")
    var color: String?

    @Option(name: .long, help: "A custom color as #RRGGBB. Derive it from the folder's accent color (an asset catalog AccentColor, a CSS/Tailwind brand color, a logo); leave it out if none is clear.")
    var colorHex: String?

    @Option(name: .long, help: "A curated Project symbol.")
    var symbol: String?

    @Option(name: .long, help: "Any SF Symbol name, exactly as Apple's SF Symbols app shows it (e.g. hammer.fill). An unknown name saves with a warning and shows a folder.")
    var symbolName: String?

    @Option(name: .long, help: "A Theme for both Dark and Light appearance.")
    var theme: String?

    @Option(name: .long, help: "The Theme for Dark appearance.")
    var themeDark: String?

    @Option(name: .long, help: "The Theme for Light appearance.")
    var themeLight: String?

    @Flag(name: .long, help: "Follow the Settings Theme (clears the Project's Theme).")
    var noTheme = false

    @Option(name: .long, help: "A layout preset, every Pane a terminal.")
    var preset: String?

    @Option(name: .long, help: "A layout document file, or - for standard input.")
    var layout: String?

    @Option(name: .long, help: "A layout document as inline JSON. \(projectLayoutSchemaText)")
    var layoutJson: String?

    @Flag(name: .long, help: "Take the layout from a live Session, as Save Session as Project does; the Session becomes a Session of the Project and shows its symbol, color and background at once.")
    var fromSession = false

    @Option(name: .long, help: "The Session for --from-session. Falls back to BATTY_SESSION_ID, then the focused Session.")
    var session: String?

    @Option(name: .long, help: "The Background Sets set of the Project's image (with --background-image).")
    var backgroundSet: String?

    @Option(name: .long, help: "The image's title in --background-set.")
    var backgroundImage: String?

    @Option(name: .long, help: "A Background Sets image by its id (full URL) from `batty background list`.")
    var backgroundId: String?

    @Option(name: .long, help: "A My Images image by its digest from `batty background list`.")
    var backgroundDigest: String?

    @Option(name: .long, help: "A local image file, copied into the Project's background folder.")
    var backgroundFile: String?

    @Flag(name: .long, help: "Remove the Project's background.")
    var noBackground = false

    @Option(name: .long, help: "The Project image's opacity in percent (0-100). A first image gets 30. Use less for a dark image under a light Theme.")
    var opacity: Int?

    @Option(name: .long, help: "The terminal's opacity over the background in percent (0-100). Default 100.")
    var terminalOpacity: Int?

    @Option(name: .long, help: "A startup command for the next terminal Tab in slot order. Repeatable. Commands still need the user's approval at the first open.")
    var startupCommand: [String] = []

    /// #0911. Listed only where `batty remote` is; the app still
    /// refuses them while the Remote Terminals opt-in is off.
    @Option(name: .long, help: ArgumentHelp(Self.remoteDescription, visibility: Self.remoteOptionVisibility))
    var remote: String?

    @Option(name: .long, help: ArgumentHelp(Self.remoteRootDescription, visibility: Self.remoteOptionVisibility))
    var remoteRoot: String?

    @Option(name: .long, help: ArgumentHelp(Self.opensOnDescription, visibility: Self.remoteOptionVisibility))
    var opensOn: String?

    @Option(name: .long, help: ArgumentHelp(RemoteTargetOption.help, visibility: Self.remoteOptionVisibility))
    var on: RemoteTargetOption?

    @Flag(name: .long, help: ArgumentHelp(Self.sharedDescription))
    var shared = false

    @Flag(name: .long, help: "Emit JSON (id, name, rootPath, paneCount, tabCount, created, shared, warnings, appliesOnNextOpen, look) instead of a sentence. look is what is now saved, as project list --json shows it.")
    var json = false

    nonisolated static let remoteDescription = "A paired server the Project can open on: its short name, else its full hostname, else 8+ hex characters of its pin."
    nonisolated static let remoteRootDescription = "The Project's folder on that server, sent as typed: ~, ~/… (the server's home; quote it) or an absolute path. Defaults to --path written ~-relative or, on create from a Session whose terminals are all on one paired server, its folder there."
    nonisolated static let opensOnDescription = "Where the Project's terminals open: this-mac or remote (needs a remote). On create, defaults to this-mac or, from a Session whose terminals are all on one paired server, remote."
    nonisolated static let noRemoteDescription = "Remove the Project's remote; it opens on this Mac."

    nonisolated static let noPathDescription = "Remove the Project's root folder on this Mac; the Project needs a remote."

    nonisolated static let sharedDescription = "Sync the Project through iCloud to the user's other Macs, as the Project Editor's Shared checkbox does. Use only when the user asks."
    nonisolated static let noSharedDescription = "Stop sharing the Project; it stays on this Mac, and other Macs keep their copy as a local Project."

    nonisolated static var remoteOptionVisibility: ArgumentVisibility {
        FeatureFlags.current.listsRemoteCLI ? .default : .hidden
    }

    /// The remote options given, in a fixed order. `noRemote` is `edit`'s.
    nonisolated func remoteOptionsUsed(noRemote: Bool = false) -> [String] {
        var used: [String] = []
        if remote != nil { used.append("--remote") }
        if remoteRoot != nil { used.append("--remote-root") }
        if opensOn != nil { used.append("--opens-on") }
        if noRemote { used.append("--no-remote") }
        return used
    }

    /// Why the remote options are refused before any XPC call (exit 1), or nil.
    nonisolated static func remoteOptionsError(used: [String], flags: FeatureFlags) -> String? {
        guard let first = used.first, !flags.listsRemoteCLI else { return nil }
        return "\(first) isn't available in this build"
    }

    /// `~`, `~/…` or `/…`, after trimming. `ProjectValidator` applies the same rule.
    nonisolated static func isRemoteRootShape(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/")
    }

    /// Whether `create` may leave out `--path`: the Project has a folder on a
    /// server, wherever it opens.
    nonisolated var hasFolderOnAServer: Bool { remote != nil && remoteRoot != nil }

    /// The usage rules for the remote options. With the flag off they are
    /// skipped, so the run's "isn't available" refusal wins.
    nonisolated func validateRemote(flags: FeatureFlags, creating: Bool, noRemote: Bool = false) throws {
        guard flags.listsRemoteCLI else { return }
        if noRemote {
            if remote != nil || remoteRoot != nil || opensOn != nil {
                throw ValidationError("--no-remote can't be used with --remote, --remote-root or --opens-on")
            }
        }
        if creating, remote == nil, remoteRoot != nil || opensOn != nil {
            throw ValidationError("--remote-root and --opens-on need --remote")
        }
        if let remote, remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--remote needs a server's short name")
        }
        if let remoteRoot, !Self.isRemoteRootShape(remoteRoot) {
            throw ValidationError("--remote-root must be ~, start with ~/ or start with /")
        }
        if let opensOn, ProjectOpensOnOption(rawValue: opensOn) == nil {
            throw ValidationError("--opens-on must be this-mac or remote")
        }
    }

    var imageSourceCount: Int {
        [backgroundSet != nil || backgroundImage != nil, backgroundId != nil, backgroundDigest != nil, backgroundFile != nil, noBackground].filter { $0 }.count
    }

    var layoutSourceCount: Int {
        [preset != nil, layout != nil, layoutJson != nil, fromSession].filter { $0 }.count
    }

    /// Whether any field is given, for `edit`.
    var changesSomething: Bool {
        name != nil || path != nil || color != nil || colorHex != nil || symbol != nil || symbolName != nil
            || theme != nil || themeDark != nil || themeLight != nil || noTheme || layoutSourceCount > 0
            || imageSourceCount > 0 || opacity != nil || terminalOpacity != nil || !startupCommand.isEmpty
            || !remoteOptionsUsed().isEmpty || shared
    }

    nonisolated func validateCommon(creating: Bool, flags: FeatureFlags = .current) throws {
        if let message = EmptyArgument.message(path, "--path") {
            throw ValidationError(creating || !flags.listsRemoteCLI ? message : message + "; to clear the folder use --no-path")
        }
        try refuseEmpty([(layout, "--layout"), (backgroundFile, "--background-file")])
        if color != nil, colorHex != nil { throw ValidationError("--color and --color-hex can't be used together") }
        if symbol != nil, symbolName != nil { throw ValidationError("--symbol and --symbol-name can't be used together") }
        if [theme != nil, themeDark != nil || themeLight != nil, noTheme].filter({ $0 }).count > 1 {
            throw ValidationError("use one of --theme, --theme-dark/--theme-light and --no-theme")
        }
        if layoutSourceCount > 1 { throw ValidationError("use one of --preset, --layout, --layout-json and --from-session") }
        if imageSourceCount > 1 {
            throw ValidationError("use one of --background-set/--background-image, --background-id, --background-digest, --background-file and --no-background")
        }
        if noBackground, opacity != nil || terminalOpacity != nil {
            throw ValidationError("--no-background can't be used with --opacity or --terminal-opacity")
        }
        if (backgroundSet == nil) != (backgroundImage == nil) {
            throw ValidationError("--background-set and --background-image go together")
        }
        if session != nil, !fromSession { throw ValidationError("--session needs --from-session") }
        if let session, UUID(uuidString: session) == nil { throw ValidationError("--session must be a Session id") }
        for (flag, value) in [("--opacity", opacity), ("--terminal-opacity", terminalOpacity)] {
            if let value, !(0...100).contains(value) { throw ValidationError("\(flag) must be from 0 to 100") }
        }
        if let preset, !ProjectVocabulary.presetNames.contains(preset) {
            throw ValidationError("--preset must be one of \(ProjectVocabulary.presetNames.joined(separator: ", "))")
        }
        if let color, !ProjectVocabulary.colorNames.contains(color) {
            throw ValidationError("--color must be one of \(ProjectVocabulary.colorNames.joined(separator: ", "))")
        }
        if let symbol, !ProjectVocabulary.symbolNames.contains(symbol) {
            throw ValidationError("--symbol must be one of \(ProjectVocabulary.symbolNames.joined(separator: ", ")), or use --symbol-name")
        }
    }

    nonisolated static func resolvedPath(_ path: String, cwd: String) -> String {
        ProjectLayoutDocument.absolute(path, cwd: cwd)
    }

    /// The bytes of `--layout`: `-` reads `standardInput` to its end, any
    /// other value is a file resolved against `cwd`.
    nonisolated static func layoutData(from argument: String, cwd: String, standardInput: FileHandle) throws(ProjectWriteCLIError) -> Data {
        if argument == "-" { return standardInput.readDataToEndOfFile() }
        let file = resolvedPath(argument, cwd: cwd)
        guard let data = FileManager.default.contents(atPath: file) else {
            throw ProjectWriteCLIError("can't read the layout file \(file)")
        }
        return data
    }

    nonisolated func request(target: String?, cwd: String, environment: [String: String], standardInput: FileHandle, noRemote: Bool = false, noShared: Bool = false, noPath: Bool = false) throws(ProjectWriteCLIError) -> ProjectWriteRequest {
        var layoutSource: ProjectWriteRequest.LayoutSource?
        if let preset { layoutSource = .preset(preset) }
        let documentData: Data? = if let layout {
            try Self.layoutData(from: layout, cwd: cwd, standardInput: standardInput)
        } else {
            layoutJson.map { Data($0.utf8) }
        }
        if let documentData {
            do {
                layoutSource = .document(try ProjectLayoutDocument.parse(documentData).resolvingFiles(against: cwd))
            } catch {
                throw ProjectWriteCLIError(error.message)
            }
        }
        var environmentSessionID: UUID?
        if case let .value(id) = BattyContextEnvironment.lookup(.sessionID, in: environment) { environmentSessionID = id }
        let sessionID = session.flatMap(UUID.init(uuidString:)) ?? environmentSessionID
        if fromSession { layoutSource = .fromSession(session.flatMap(UUID.init(uuidString:))) }
        var background: ProjectWriteRequest.BackgroundChoice?
        if let backgroundSet, let backgroundImage { background = .hosted(set: backgroundSet, title: backgroundImage) }
        if let backgroundId { background = .hostedID(backgroundId) }
        if let backgroundDigest { background = .myImage(digest: backgroundDigest) }
        if let backgroundFile { background = .file(Self.resolvedPath(backgroundFile, cwd: cwd)) }
        if noBackground { background = ProjectWriteRequest.BackgroundChoice.none }
        return ProjectWriteRequest(
            target: target, name: name, rootPath: path.map { Self.resolvedPath($0, cwd: cwd) }, clearRoot: noPath ? true : nil,
            color: color, colorHex: colorHex, symbol: symbol, symbolName: symbolName,
            themeDark: theme ?? themeDark, themeLight: theme ?? themeLight, clearTheme: noTheme,
            layout: layoutSource, background: background,
            imageOpacityPercent: opacity, terminalOpacityPercent: terminalOpacity,
            startupCommands: startupCommand.isEmpty ? nil : startupCommand,
            callerSessionID: sessionID,
            remoteServer: remote?.trimmingCharacters(in: .whitespacesAndNewlines), clearRemote: noRemote ? true : nil, remoteRoot: remoteRoot?.trimmingCharacters(in: .whitespacesAndNewlines), opensOn: opensOn,
            shared: shared ? true : (noShared ? false : nil))
    }

    nonisolated func run(
        verb: String, target: String?, noRemote: Bool = false, noShared: Bool = false, noPath: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        connect: () throws -> NSXPCListenerEndpoint = { try resolveProjectAppEndpoint() }
    ) throws {
        if let message = Self.remoteOptionsError(used: remoteOptionsUsed(noRemote: noRemote), flags: .current) {
            fputs("batty: \(message)\n", stderr)
            throw ExitCode.failure
        }
        let request: ProjectWriteRequest
        do {
            request = try self.request(
                target: target, cwd: FileManager.default.currentDirectoryPath,
                environment: environment, standardInput: .standardInput, noRemote: noRemote, noShared: noShared, noPath: noPath)
        } catch {
            fputs("batty: \(error.message)\n", stderr)
            throw ExitCode(XPCExitCode.requestFailed)
        }
        let endpoint = try connect()
        switch AppServiceClient.projectWrite(verb: verb, request: request, endpoint: endpoint, timeout: TimeInterval(ProjectWriteRequest.timeoutSeconds + 10)) {
        case .success(let reply):
            for warning in reply.warnings { fputs("batty: warning: \(warning)\n", stderr) }
            if let message = Self.ignoredRemoteError(request: request, reply: reply) {
                fputs("batty: \(message)\n", stderr)
                throw ExitCode.failure
            }
            if let message = Self.ignoredNoPathError(request: request, reply: reply) {
                fputs("batty: \(message)\n", stderr)
                throw ExitCode.failure
            }
            if let message = Self.ignoredSharedError(request: request, reply: reply) {
                fputs("batty: \(message)\n", stderr)
                throw ExitCode.failure
            }
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                guard let data = try? encoder.encode(reply), let text = String(data: data, encoding: .utf8) else {
                    fputs("batty: failed to encode the Project as JSON\n", stderr)
                    throw ExitCode.failure
                }
                print(text)
            } else {
                print(Self.sentence(for: reply))
            }
        case .unreachable:
            fputs("batty: app unavailable\n", stderr)
            throw ExitCode(XPCExitCode.appUnavailable)
        case .requestFailed(let message):
            fputs("batty: request failed — \(message)\n", stderr)
            throw ExitCode(XPCExitCode.requestFailed)
        case .appTerminated:
            fputs("batty: app terminated\n", stderr)
            throw ExitCode(XPCExitCode.sessionTerminated)
        }
    }

    /// An app older than the remote fields saves without them; a newer app
    /// always answers a request that has them with `opensOn`.
    nonisolated static func ignoredRemoteError(request: ProjectWriteRequest, reply: ProjectWriteReply) -> String? {
        guard request.hasRemoteFields, reply.opensOn == nil else { return nil }
        let option = request.remoteServer != nil ? "--remote"
            : request.remoteRoot != nil ? "--remote-root"
            : request.opensOn != nil ? "--opens-on" : "--no-remote"
        return "this Batty ignored \(option); update Batty"
    }

    /// An app older than `clearRoot` saves without it and keeps the folder.
    nonisolated static func ignoredNoPathError(request: ProjectWriteRequest, reply: ProjectWriteReply) -> String? {
        guard request.clearRoot == true, !reply.rootPath.isEmpty else { return nil }
        return "this Batty ignored --no-path; update Batty"
    }

    /// An app older than `shared` saves without it and never answers with it.
    nonisolated static func ignoredSharedError(request: ProjectWriteRequest, reply: ProjectWriteReply) -> String? {
        guard let shared = request.shared, reply.shared == nil else { return nil }
        return "this Batty ignored \(shared ? "--shared" : "--no-shared"), but saved the Project; update Batty"
    }

    nonisolated static func sentence(for reply: ProjectWriteReply) -> String {
        var text = "\(reply.created ? "Created" : "Updated") \(reply.shared == true ? "Shared " : "")Project \"\(reply.name)\""
        if !reply.appliesOnNextOpen.isEmpty {
            text += " (\(reply.appliesOnNextOpen.joined(separator: ", ")) applies the next time the Project opens)"
        }
        return text
    }

    nonisolated static func properties(edit: Bool) -> [String: CapabilitiesPropertyPayload] {
        func option(_ key: String, _ description: String, type: String = "string", enumValues: [String]? = nil, minimum: Int? = nil, maximum: Int? = nil) -> CapabilitiesPropertyPayload {
            CapabilitiesPropertyPayload(cliKind: .option, names: ["--\(key)"], type: type, description: description, required: false, enumValues: enumValues, minimum: minimum, maximum: maximum)
        }
        func flag(_ key: String, _ description: String) -> CapabilitiesPropertyPayload {
            CapabilitiesPropertyPayload(cliKind: .flag, names: ["--\(key)"], type: "boolean", description: description, required: false, defaultValue: "false")
        }
        return [
            "name": option("name", edit ? "Rename the Project. Names are unique, ignoring case." : "The Project's name (required unless from-session). Names are unique, ignoring case."),
            "path": option("path", "The Project's root folder on this Mac: an absolute path (a relative one is resolved against the CLI's current folder). It doesn't have to exist yet. Required on create unless from-session, or a remote with a remote-root."),
            "color": option("color", "A palette color.", enumValues: ProjectVocabulary.colorNames),
            "color-hex": option("color-hex", "A custom color as #RRGGBB. Derive it from the folder's accent color (an asset catalog AccentColor, a CSS/Tailwind brand color, a logo); leave it out if none is clear."),
            "symbol": option("symbol", "A curated Project symbol.", enumValues: ProjectVocabulary.symbolNames),
            "symbol-name": option("symbol-name", "Any SF Symbol name, exactly as Apple's SF Symbols app shows it (e.g. hammer.fill). An unknown name saves with a warning and shows a folder."),
            "theme": option("theme", "A Theme for both Dark and Light appearance."),
            "theme-dark": option("theme-dark", "The Theme for Dark appearance."),
            "theme-light": option("theme-light", "The Theme for Light appearance."),
            "no-theme": flag("no-theme", "Follow the Settings Theme (clears the Project's Theme)."),
            "preset": option("preset", "A layout preset, every Pane a terminal\(edit ? "; replaces the layout, which open Sessions pick up at the next open" : "").", enumValues: ProjectVocabulary.presetNames),
            "layout": option("layout", "A layout document file path, or - for standard input (not available over MCP; use layout-json)."),
            "layout-json": option("layout-json", "A layout document as inline JSON. \(projectLayoutSchemaText)"),
            "from-session": flag("from-session", "Take the layout from a live Session, as Save Session as Project does; the Session becomes a Session of the Project and shows its symbol, color and background at once."),
            "session": option("session", "The Session id for from-session. Falls back to BATTY_SESSION_ID, then the focused Session."),
            "background-set": option("background-set", "The Background Sets set of the Project's image (with background-image)."),
            "background-image": option("background-image", "The image's title in background-set."),
            "background-id": option("background-id", "A Background Sets image by its id (full URL) from background list."),
            "background-digest": option("background-digest", "A My Images image by its digest from background list."),
            "background-file": option("background-file", "A local image file, copied into the Project's background folder."),
            "no-background": flag("no-background", "Remove the Project's background."),
            "opacity": option("opacity", "The Project image's opacity in percent. A first image gets 30; use less for a dark image under a light Theme; needs an image.", type: "integer", minimum: 0, maximum: 100),
            "terminal-opacity": option("terminal-opacity", "The terminal's opacity over the background in percent. Default 100.", type: "integer", minimum: 0, maximum: 100),
            "startup-command": CapabilitiesPropertyPayload(cliKind: .option, names: ["--startup-command"], type: "array", description: "Startup commands, one per terminal Tab in slot order. They still need the user's approval at the first open.", required: false),
            "shared": flag("shared", sharedDescription),
            "json": flag("json", "Emit JSON (id, name, rootPath, paneCount, tabCount, created, shared, warnings, appliesOnNextOpen, look) instead of a sentence. look is what is now saved, as project list --json shows it."),
        ]
    }

    /// The remote options' schema entries, listed only with `listsRemoteCLI`.
    nonisolated static func remoteProperties(edit: Bool) -> [String: CapabilitiesPropertyPayload] {
        var properties: [String: CapabilitiesPropertyPayload] = [
            "remote": CapabilitiesPropertyPayload(cliKind: .option, names: ["--remote"], type: "string", description: remoteDescription, required: false),
            "remote-root": CapabilitiesPropertyPayload(cliKind: .option, names: ["--remote-root"], type: "string", description: remoteRootDescription, required: false),
            "opens-on": CapabilitiesPropertyPayload(cliKind: .option, names: ["--opens-on"], type: "string", description: opensOnDescription, required: false,
                                                    enumValues: ProjectOpensOnOption.allCases.map(\.rawValue)),
        ]
        if edit {
            properties["no-remote"] = CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-remote"], type: "boolean", description: noRemoteDescription, required: false, defaultValue: "false")
            properties["no-path"] = CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-path"], type: "boolean", description: noPathDescription, required: false, defaultValue: "false")
        }
        return properties
    }

    nonisolated static func remoteConflicts(edit: Bool) -> [CapabilitiesConstraintPayload] {
        guard edit else {
            return ["remote-root", "opens-on"].map {
                .requires(parameter: $0, requiresParameter: "remote", allowedValues: nil, allowsOmission: false, description: "--remote-root and --opens-on need --remote")
            }
        }
        return ["remote", "remote-root", "opens-on"].map {
            .mutuallyExclusive(["no-remote", $0], description: "--no-remote can't be used with --remote, --remote-root or --opens-on")
        } + [.mutuallyExclusive(["path", "no-path"], description: "--path and --no-path can't be used together")]
    }

    /// The schema with the remote options merged in when `flags` lists them.
    nonisolated static func inputSchema(_ base: CapabilitiesInputSchemaPayload, edit: Bool, flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        guard flags.listsRemoteCLI else { return base }
        return CapabilitiesInputSchemaPayload(
            properties: base.properties.merging(remoteProperties(edit: edit)) { current, _ in current },
            required: base.required,
            conflicts: base.conflicts + remoteConflicts(edit: edit)
        ).addingRemoteTarget(flags: flags)
    }

    nonisolated static let conflicts: [CapabilitiesConstraintPayload] = [
        .mutuallyExclusive(["color", "color-hex"], description: "--color and --color-hex can't be used together"),
        .mutuallyExclusive(["symbol", "symbol-name"], description: "--symbol and --symbol-name can't be used together"),
        .mutuallyExclusive(["theme", "theme-dark", "no-theme"], description: "use one of --theme, --theme-dark/--theme-light and --no-theme"),
        .mutuallyExclusive(["theme", "theme-light", "no-theme"], description: "use one of --theme, --theme-dark/--theme-light and --no-theme"),
        .mutuallyExclusive(["preset", "layout", "layout-json", "from-session"], description: "use one of --preset, --layout, --layout-json and --from-session"),
        .mutuallyExclusive(["background-set", "background-id", "background-digest", "background-file", "no-background"], description: "use one of --background-set/--background-image, --background-id, --background-digest, --background-file and --no-background"),
        .mutuallyExclusive(["no-background", "opacity"], description: "--no-background can't be used with --opacity or --terminal-opacity"),
        .mutuallyExclusive(["no-background", "terminal-opacity"], description: "--no-background can't be used with --opacity or --terminal-opacity"),
        .requires(parameter: "background-set", requiresParameter: "background-image", allowedValues: nil, allowsOmission: false, description: "--background-set and --background-image go together"),
        .requires(parameter: "background-image", requiresParameter: "background-set", allowedValues: nil, allowsOmission: false, description: "--background-set and --background-image go together"),
        .requires(parameter: "session", requiresParameter: "from-session", allowedValues: nil, allowsOmission: false, description: "--session needs --from-session"),
    ]
}

struct ProjectWriteCLIError: Error, Equatable {
    let message: String

    init(_ message: String) { self.message = message }
}

/// `batty project create` — saves a new Project. Never overwrites a Project
/// and never approves startup commands.
struct ProjectCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Save a new Project: its root, look, layout and background.",
        discussion: """
        Needs --name and --path unless --from-session; with --remote and \
        --remote-root the Project needs no --path. Defaults: color blue, \
        symbol folder, the Settings Theme, one terminal Pane, no background. \
        A name already in use (ignoring case) exits 4 and nothing is saved; \
        change it with `batty project edit`. \
        Errors name the field and exit 4; warnings (a Tab folder that doesn't \
        exist yet, an unknown Theme) go to stderr and don't stop the save. \
        Startup commands are never approved here: the first `batty project \
        open` asks the user. --shared syncs the Project through iCloud to \
        the user's other Macs.

        \(projectLayoutSchemaText)
        """
    )

    @OptionGroup var options: ProjectWriteOptions

    nonisolated func validate() throws {
        try options.validateCommon(creating: true)
        try options.validateRemote(flags: .current, creating: true)
        if !options.fromSession, options.name == nil || (options.path == nil && !options.hasFolderOnAServer) {
            throw ValidationError("--name and --path are required unless --from-session; --remote with --remote-root also replaces --path")
        }
    }

    nonisolated func run() throws {
        try options.run(verb: XPCVerb.projectCreate, target: nil)
    }
}

/// `batty project edit <name|id>` — changes only the fields given, then
/// applies name, color, symbol, Theme and background to open Sessions.
struct ProjectEditCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "edit",
        abstract: "Change the given fields of a saved Project.",
        discussion: """
        Fields not given keep their stored values, including Pane and Tab \
        backgrounds. --preset, --layout, --layout-json and --from-session \
        replace the whole layout; open Sessions pick up a layout change the \
        next time the Project opens, and the other changes at once. \
        --opacity alone changes the opacity of the existing image. An \
        unknown name exits 4 and lists the close matches.

        \(projectLayoutSchemaText)
        """
    )

    @Argument(help: "The saved Project's name (case-insensitive) or id.")
    var target: String

    @OptionGroup var options: ProjectWriteOptions

    @Flag(name: .long, help: ArgumentHelp(ProjectWriteOptions.noRemoteDescription, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var noRemote = false

    @Flag(name: .long, help: ArgumentHelp(ProjectWriteOptions.noPathDescription, visibility: ProjectWriteOptions.remoteOptionVisibility))
    var noPath = false

    @Flag(name: .long, help: ArgumentHelp(ProjectWriteOptions.noSharedDescription))
    var noShared = false

    nonisolated func validate() throws {
        if target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("the Project name must not be empty")
        }
        try options.validateCommon(creating: false)
        try options.validateRemote(flags: .current, creating: false, noRemote: noRemote)
        if options.shared, noShared { throw ValidationError("--shared and --no-shared can't be used together") }
        if options.path != nil, noPath { throw ValidationError("--path and --no-path can't be used together") }
        if !options.changesSomething, !noRemote, !noShared, !noPath { throw ValidationError("give at least one field to change") }
    }

    nonisolated func run() throws {
        try options.run(verb: XPCVerb.projectEdit, target: target, noRemote: noRemote, noShared: noShared, noPath: noPath)
    }
}

extension ProjectCreateCommand: RemoteTargetCommand {
    nonisolated var on: RemoteTargetOption? { options.on }
}

extension ProjectEditCommand: RemoteTargetCommand {
    nonisolated var on: RemoteTargetOption? { options.on }
}

extension ProjectCreateCommand: FromSessionCommand {
    nonisolated var usesFromSession: Bool { options.fromSession }
    nonisolated var namesSession: Bool { options.session != nil }
}

extension ProjectEditCommand: FromSessionCommand {
    nonisolated var usesFromSession: Bool { options.fromSession }
    nonisolated var namesSession: Bool { options.session != nil }
}

extension ProjectCreateCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Needs name and path unless from-session. symbol/color for a named choice (green, hammer); symbol-name/color-hex for anything else, such as the folder's accent. Defaults: blue, folder. A name in use fails; use project edit." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: ProjectWriteOptions.properties(edit: false), conflicts: ProjectWriteOptions.conflicts)
    }

    /// Adds the remote options only where `batty remote` is listed (#0911).
    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        ProjectWriteOptions.inputSchema(capabilitiesInputSchema, edit: false, flags: flags)
    }
}

extension ProjectEditCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "Fields not given keep their values. preset, layout, layout-json and from-session replace the whole layout, which open Sessions get at the next open." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        var properties = ProjectWriteOptions.properties(edit: true)
        properties["target"] = CapabilitiesPropertyPayload(cliKind: .positional, type: "string", description: "The saved Project's name (case-insensitive) or id.", required: true)
        properties["no-shared"] = CapabilitiesPropertyPayload(cliKind: .flag, names: ["--no-shared"], type: "boolean", description: ProjectWriteOptions.noSharedDescription, required: false, defaultValue: "false")
        return CapabilitiesInputSchemaPayload(
            properties: properties, required: ["target"],
            conflicts: ProjectWriteOptions.conflicts + [.mutuallyExclusive(["shared", "no-shared"], description: "--shared and --no-shared can't be used together")])
    }

    /// Adds the remote options only where `batty remote` is listed (#0911).
    nonisolated static func capabilitiesInputSchema(flags: FeatureFlags) -> CapabilitiesInputSchemaPayload {
        ProjectWriteOptions.inputSchema(capabilitiesInputSchema, edit: true, flags: flags)
    }
}

