// BackgroundCommand.swift

import ArgumentParser
import BattyXPCCore
import Foundation

/// `batty background` — the images Batty can use, and applying one to a
/// live Session, Pane or Tab. The app owns the Background Sets catalogs and
/// My Images and answers over XPC.
struct BackgroundNounCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "background",
        abstract: "List background images, or apply one to a Session, Pane or Tab.",
        subcommands: [BackgroundListCommand.self, BackgroundApplyCommand.self]
    )
}

struct BackgroundListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List Background Sets images and My Images.",
        discussion: """
        Lists every image in the Background Sets catalogs Batty has loaded, \
        with its set, title and id (the full-size URL, which is stable), and \
        My Images by digest. Pass an id to `batty project create \
        --background-id`, or a digest to --background-digest. Batty never \
        fetches the built-in catalog before Background Sets has been opened \
        once; until then only a saved copy is listed. Catalog problems are \
        warnings on stderr; nothing to list exits 4. Read-only.
        """
    )

    @Option(name: .long, help: "Only this set (case-insensitive, exact). \"My Images\" lists My Images.")
    var set: String?

    @Flag(name: .long, help: "Emit JSON (images with set, title, id, source, thumbnailURL, fullURL, catalogURL, downloaded, digest; warnings).")
    var json = false

    nonisolated func run() throws {
        try run(environment: ProcessInfo.processInfo.environment)
    }

    nonisolated func run(environment: [String: String], report: (String) -> Void = { fputs($0 + "\n", stderr) }) throws {
        try AppConnectDance.refuseInRemoteTerminal(.background, environment: environment, report: report)
        let endpoint = try resolveProjectAppEndpoint()
        switch AppServiceClient.backgroundList(endpoint: endpoint, request: BackgroundListRequest(set: set), timeout: TimeInterval(BackgroundListRequest.timeoutSeconds + 5)) {
        case .success(let reply):
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                guard let data = try? encoder.encode(reply), let text = String(data: data, encoding: .utf8) else {
                    fputs("batty: failed to encode the background list as JSON\n", stderr)
                    throw ExitCode.failure
                }
                print(text)
            } else {
                for warning in reply.warnings { fputs("batty: warning: \(warning)\n", stderr) }
                print(Self.table(reply.images))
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

    nonisolated static func table(_ images: [BackgroundListEntry]) -> String {
        guard !images.isEmpty else { return "No background images." }
        let rows = images.map { ($0.set, $0.title, $0.id, $0.downloaded ? "yes" : "no") }
        let setWidth = max("SET".count, rows.map(\.0.count).max() ?? 0) + 2
        let titleWidth = max("TITLE".count, rows.map(\.1.count).max() ?? 0) + 2
        let idWidth = max("ID".count, rows.map(\.2.count).max() ?? 0) + 2
        func pad(_ text: String, _ width: Int) -> String {
            text + String(repeating: " ", count: max(0, width - text.count))
        }
        var lines = [pad("SET", setWidth) + pad("TITLE", titleWidth) + pad("ID", idWidth) + "DOWNLOADED"]
        for (set, title, id, downloaded) in rows {
            lines.append(pad(set, setWidth) + pad(title, titleWidth) + pad(id, idWidth) + downloaded)
        }
        return lines.joined(separator: "\n")
    }
}

extension BackgroundListCommand: CapabilitiesDescribable {
    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        CapabilitiesInputSchemaPayload(properties: [
            "set": CapabilitiesPropertyPayload(cliKind: .option, names: ["--set"], type: "string", description: "Only this set (case-insensitive, exact). \"My Images\" lists My Images.", required: false),
            "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit JSON (images with set, title, id, source, thumbnailURL, fullURL, catalogURL, downloaded, digest; warnings).", required: false, defaultValue: "false"),
        ])
    }
}

/// `batty background apply`: the Set Session/Pane/Tab Background sheet.
/// Changes only the live level, never a Project.
struct BackgroundApplyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apply",
        abstract: "Set the background of a live session, pane or tab.",
        discussion: """
        Targets the session (the default, falling back to BATTY_SESSION_ID \
        then the focused session), or --pane or --tab. Give one image source \
        (--background-set with --background-image, --background-id, \
        --background-digest or --background-file), --none to follow the next \
        level again, or only --opacity/--terminal-opacity to change the \
        current image. A new image starts at 30% opacity unless --opacity is \
        given; replacing an image keeps its opacity. Setting a pane replaces \
        its tabs' own backgrounds, as the sheet does. A Background Sets image \
        may be downloaded first. An image that can't be fetched or copied \
        changes nothing and exits 4. Never changes a Project. \
        `batty list --json` and `session info --json` show each level's \
        `background`.
        """
    )

    static let levelMessage = "use at most one of --session, --pane and --tab"
    static let sourceMessage = "use one of --background-set/--background-image, --background-id, --background-digest, --background-file and --none"
    static let pairMessage = "--background-set and --background-image go together"
    static let noneOpacityMessage = "--none can't be used with --opacity or --terminal-opacity"
    static let needsSomethingMessage = "give an image source, --none, --opacity or --terminal-opacity"

    @Option(name: .long, help: "Session id. The default level; falls back to BATTY_SESSION_ID, then the focused session.")
    var session: String?

    @Option(name: .long, help: "A terminal pane id.")
    var pane: String?

    @Option(name: .long, help: "A tab id.")
    var tab: String?

    @Option(name: .long, help: "The Background Sets set of the image (with --background-image).")
    var backgroundSet: String?

    @Option(name: .long, help: "The image's title in --background-set.")
    var backgroundImage: String?

    @Option(name: .long, help: "A Background Sets image by its id (full URL) from `batty background list`.")
    var backgroundId: String?

    @Option(name: .long, help: "A My Images image by its digest from `batty background list`.")
    var backgroundDigest: String?

    @Option(name: .long, help: "A local image file.")
    var backgroundFile: String?

    @Flag(name: .long, help: "Remove the level's background so it follows the next level.")
    var none = false

    @Option(name: .long, help: "The image's opacity in percent (0-100).")
    var opacity: Int?

    @Option(name: .long, help: "The terminal's opacity over the background in percent (0-100).")
    var terminalOpacity: Int?

    @Flag(name: .long, help: "Emit the level, id, image path, opacities and whether it follows the next level as JSON.")
    var json = false

    var sourceCount: Int {
        [backgroundSet != nil || backgroundImage != nil, backgroundId != nil, backgroundDigest != nil, backgroundFile != nil, none].filter { $0 }.count
    }

    func validate() throws {
        if [session != nil, pane != nil, tab != nil].filter({ $0 }).count > 1 { throw ValidationError(Self.levelMessage) }
        if sourceCount > 1 { throw ValidationError(Self.sourceMessage) }
        if (backgroundSet == nil) != (backgroundImage == nil) { throw ValidationError(Self.pairMessage) }
        if none, opacity != nil || terminalOpacity != nil { throw ValidationError(Self.noneOpacityMessage) }
        if sourceCount == 0, opacity == nil, terminalOpacity == nil { throw ValidationError(Self.needsSomethingMessage) }
        for (flag, value) in [("--opacity", opacity), ("--terminal-opacity", terminalOpacity)] {
            if let value, !(0...100).contains(value) { throw ValidationError("\(flag) must be from 0 to 100") }
        }
    }

    /// `sessionID` is the resolved `--session` chain, used only when no
    /// `--pane` or `--tab` is given.
    nonisolated func makeRequest(sessionID: UUID?, paneID: UUID?, tabID: UUID?, cwd: String) -> BackgroundApplyRequest {
        let level: BackgroundApplyRequest.Level
        if let paneID {
            level = .pane(paneID)
        } else if let tabID {
            level = .tab(tabID)
        } else {
            level = .session(sessionID)
        }
        var source: ProjectWriteRequest.BackgroundChoice?
        if let backgroundSet, let backgroundImage { source = .hosted(set: backgroundSet, title: backgroundImage) }
        if let backgroundId { source = .hostedID(backgroundId) }
        if let backgroundDigest { source = .myImage(digest: backgroundDigest) }
        if let backgroundFile { source = .file(ProjectLayoutDocument.absolute(backgroundFile, cwd: cwd)) }
        if none { source = ProjectWriteRequest.BackgroundChoice.none }
        return BackgroundApplyRequest(level: level, source: source, imageOpacityPercent: opacity, terminalOpacityPercent: terminalOpacity)
    }

    nonisolated func run() throws {
        try run(environment: ProcessInfo.processInfo.environment)
    }

    nonisolated func run(environment: [String: String], report: (String) -> Void = { fputs($0 + "\n", stderr) }) throws {
        try AppConnectDance.refuseInRemoteTerminal(.background, environment: environment, report: report)
        let paneID = try parseUUIDFlag(pane, name: "pane")
        let tabID = try parseUUIDFlag(tab, name: "tab")
        let sessionID = paneID == nil && tabID == nil ? try resolveTargetSessionID(flag: session) : nil
        let request = makeRequest(sessionID: sessionID, paneID: paneID, tabID: tabID, cwd: FileManager.default.currentDirectoryPath)
        try runEditVerb(verb: XPCVerb.backgroundApply, request: request, replyType: BackgroundApplyReply.self,
                        timeout: TimeInterval(BackgroundApplyRequest.timeoutSeconds + 10), json: json)
    }
}

extension BackgroundApplyCommand: CapabilitiesDescribable {
    nonisolated static var agentNotes: String? { "A new image starts at 30% opacity unless opacity is given; a replacement keeps the old opacity. Setting a Pane replaces its Tabs' backgrounds. Never changes a Project. `list`/`session_info` show each level's background." }

    nonisolated static var capabilitiesInputSchema: CapabilitiesInputSchemaPayload {
        func option(_ key: String, _ description: String, type: String = "string", minimum: Int? = nil, maximum: Int? = nil) -> CapabilitiesPropertyPayload {
            CapabilitiesPropertyPayload(cliKind: .option, names: ["--\(key)"], type: type, description: description, required: false, minimum: minimum, maximum: maximum)
        }
        return CapabilitiesInputSchemaPayload(
            properties: [
                "session": option("session", "Session id. The default level; falls back to BATTY_SESSION_ID, then the focused session."),
                "pane": option("pane", "A terminal pane id."),
                "tab": option("tab", "A tab id."),
                "background-set": option("background-set", "The Background Sets set of the image (with background-image)."),
                "background-image": option("background-image", "The image's title in background-set."),
                "background-id": option("background-id", "A Background Sets image by its id (full URL) from background list."),
                "background-digest": option("background-digest", "A My Images image by its digest from background list."),
                "background-file": option("background-file", "A local image file (absolute, or relative to the CLI's current folder)."),
                "none": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--none"], type: "boolean", description: "Remove the level's background so it follows the next level.", required: false, defaultValue: "false"),
                "opacity": option("opacity", "The image's opacity in percent.", type: "integer", minimum: 0, maximum: 100),
                "terminal-opacity": option("terminal-opacity", "The terminal's opacity over the background in percent.", type: "integer", minimum: 0, maximum: 100),
                "json": CapabilitiesPropertyPayload(cliKind: .flag, names: ["--json"], type: "boolean", description: "Emit the level, id, image path, opacities and whether it follows the next level as JSON.", required: false, defaultValue: "false"),
            ],
            conflicts: [
                .mutuallyExclusive(["session", "pane", "tab"], description: levelMessage),
                .mutuallyExclusive(["background-set", "background-id", "background-digest", "background-file", "none"], description: sourceMessage),
                .mutuallyExclusive(["none", "opacity"], description: noneOpacityMessage),
                .mutuallyExclusive(["none", "terminal-opacity"], description: noneOpacityMessage),
                .requires(parameter: "background-set", requiresParameter: "background-image", allowedValues: nil, allowsOmission: false, description: pairMessage),
                .requires(parameter: "background-image", requiresParameter: "background-set", allowedValues: nil, allowsOmission: false, description: pairMessage),
            ]
        )
    }
}
