// UnansweredText.swift

/// What `batty` says when no answer came back.
public nonisolated enum UnansweredText {
    public static let mayHaveBeenDone = "It may have been done: check there before trying again."
    public static let notificationMayHaveBeenShown = "The notification may have been shown."

    /// The app says that it never started the request.
    public static let notStarted = "Batty is busy and didn't get to this in time, so nothing was done. Try again."

    /// The app may have started the request, or may not.
    public static func noAnswer(verb: String) -> String {
        if XPCVerb.readOnly.contains(verb) { return "No answer came back from Batty. Try again." }
        let maybe = verb == XPCVerb.notify ? notificationMayHaveBeenShown : mayHaveBeenDone
        return "No answer came back, so it isn't known whether Batty did this. " + maybe
    }
}
