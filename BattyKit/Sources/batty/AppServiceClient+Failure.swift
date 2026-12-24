// AppServiceClient+Failure.swift

import ArgumentParser
import BattyXPCCore
import Foundation

nonisolated extension AppServiceClient.Outcome {
    /// What `batty` prints and exits with for a request that didn't succeed;
    /// nil for one that did.
    var failure: (message: String, exitCode: Int32)? {
        switch self {
        case .success: nil
        case .unreachable: ("app unavailable", XPCExitCode.appUnavailable)
        case .requestFailed(let message): ("request failed — \(message)", XPCExitCode.requestFailed)
        case .appTerminated: ("app terminated", XPCExitCode.sessionTerminated)
        case .noAnswer(let verb): (UnansweredText.noAnswer(verb: verb), XPCExitCode.sessionTerminated)
        case .notStarted: (UnansweredText.notStarted, XPCExitCode.notStarted)
        }
    }

    /// Prints why the request failed and throws its exit code.
    func fail() throws -> Never {
        let failure = failure ?? ("request failed", XPCExitCode.requestFailed)
        fputs("batty: \(failure.message)\n", stderr)
        throw ExitCode(failure.exitCode)
    }
}
