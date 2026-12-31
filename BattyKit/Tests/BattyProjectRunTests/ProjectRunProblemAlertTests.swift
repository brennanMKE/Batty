// ProjectRunProblemAlertTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// The alerts of an open on a server that keeps Projects running, and their buttons (#1023).
@MainActor
struct ProjectRunProblemAlertTests {
    private func problem(_ step: ProjectRunProblem.Step) -> ProjectRunProblem { ProjectRunProblem(title: "Title.", text: "Text.", step: step) }

    @Test func theButtonsFollowTheNextStep() {
        #expect(ProjectOpenPresenter.buttons(for: problem(.none)).map(\.title) == ["OK"])
        #expect(ProjectOpenPresenter.buttons(for: problem(.tryAgain)).map(\.title) == ["Try Again", "Cancel"])
        #expect(ProjectOpenPresenter.buttons(for: problem(.signIn)).map(\.title) == ["Sign In\u{2026}", "Cancel"])
        #expect(ProjectOpenPresenter.buttons(for: problem(.signIn)).map(\.answer) == [.tryAgain, .close])
        #expect(ProjectOpenPresenter.buttons(for: problem(.editProject(orOpenWithoutRunning: false))).map(\.title) == ["Edit Project\u{2026}", "Cancel"])
        #expect(ProjectOpenPresenter.buttons(for: problem(.editProject(orOpenWithoutRunning: true))).map(\.title)
            == ["Edit Project\u{2026}", "Cancel", "Open Without Running"])
    }

    @Test func theAlertAnswersWithItsButton() async {
        for (index, expected) in [ProjectOpenPresenter.ProblemAnswer.editProject, .close, .openWithoutRunning].enumerated() {
            let answers = AsyncMailbox<ProjectOpenPresenter.ProblemAnswer>()
            ProjectOpenPresenter.showProblem(problem(.editProject(orOpenWithoutRunning: true)), runModal: { alert in
                #expect(alert.messageText == "Title." && alert.informativeText == "Text." && alert.buttons.count == 3)
                return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
            }, answer: { answers.put($0) })
            #expect(await answers.next() == expected)
        }
    }

    /// Each answer to the alert, and what it does next.
    @Test func theAnswersLeadOn() async throws {
        let w = try ProjectRunOpenWorld(pin: "aa11", calls: RunCallProxy { _ in .failure(RunCallProxy.lost) })
        defer { w.tearDown() }
        var shown: [ProjectRunProblem] = [], edited: [UUID] = [], errors = 0
        var answers: [ProjectOpenPresenter.ProblemAnswer] = [.tryAgain, .editProject]
        ProjectOpenPresenter.open(
            id: w.id, mode: .focusExistingOrOpen, onServer: w.remote, in: w.store,
            showProblem: { problem, answer in
                shown.append(problem)
                answer(answers.removeFirst())
            },
            editProject: { edited.append($1) }, showError: { _ in errors += 1 })
        await w.finish(\.projectOpenTask)
        await w.finish(\.projectOpenTask)
        #expect(shown.count == 2 && shown[0] == shown[1] && edited == [w.id] && errors == 0)
        #expect(w.calls.kinds == ["run", "run"])
    }

    /// It opens every time. What the server doesn't allow is said once.
    @Test func whatTheServerDoesNotAllowIsSaidOnce() async throws {
        let run = RunningProjectFixtures.run([RunningProjectFixtures.running("a", "Server", terminal: "t-a")])
        let info = RunningProjectFixtures.info("t-a", description: "Server")
        let w = try ProjectRunOpenWorld(pin: "aa11", calls: RunCallProxy { call in
            switch call {
            case .run(_, let project):
                var run = run
                run.projectId = project
                run.slots[0].creator = .device(name: "Other", keyHash: "bb")
                return .success(.run(run))
            case .terminals: return .success(.terminals([info]))
            case .device: return .success(.device(DeviceInfo(deviceName: "Mac", keyHash: "me", permissions: ["controlOwn", "observeOthers"])))
            default: return .failure(RunCallProxy.lost)
            }
        })
        defer { w.tearDown() }
        var shown: [ProjectRunProblem] = []
        for _ in 0..<2 {
            ProjectOpenPresenter.open(id: w.id, mode: .focusExistingOrOpen, onServer: w.remote, in: w.store, showProblem: { problem, _ in shown.append(problem) }, showError: { _ in })
            await w.finish(\.projectOpenTask)
            try w.close(try #require(w.sessions.first))
        }
        #expect(shown.map(\.title) == ["cameron doesn't let this Mac control another Mac's terminals."])
        // A program that asks is told every time.
        #expect(try #require(await w.open(fromCli: true)).get().note?.title == shown.first?.title)
        // Tabs that couldn't start are another matter at each start.
        let failed = ProjectRunProblem(title: "1 of 2", text: "")
        #expect(w.store.shouldShow(failed, of: w.id) && w.store.shouldShow(failed, of: w.id))
    }
}
