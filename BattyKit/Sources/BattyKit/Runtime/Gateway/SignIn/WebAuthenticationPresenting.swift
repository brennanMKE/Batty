// WebAuthenticationPresenting.swift

import AppKit
import AuthenticationServices
import Foundation

/// Shows the issuer's sign-in page and returns the redirect it ends on. Only ever called from a
/// user's action.
protocol WebAuthenticationPresenting {
    /// Throws `OIDCError.cancelled` when the user closes the sheet.
    func authenticate(url: URL, callbackScheme: String) async throws -> URL
}

/// `ASWebAuthenticationSession` on the key window. The callback is a custom scheme the session
/// catches itself, so the app registers no URL type. Shares the browser's session with the
/// issuer, so a recent sign-in there is reused unless `max_age` asks for a newer one.
final class ASWebAuthenticationSessionPresenter: NSObject, WebAuthenticationPresenting, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme)) { [weak self] callback, error in
                DispatchQueue.main.async { self?.session = nil }
                if let callback {
                    continuation.resume(returning: callback)
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    continuation.resume(throwing: OIDCError.cancelled)
                } else {
                    continuation.resume(throwing: error ?? OIDCError.missingCode)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                self.session = nil
                continuation.resume(throwing: OIDCError.missingCode)
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow() }
    }
}
