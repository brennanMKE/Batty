// remote-loop-login.swift
//
// Types at the login window of a disposable test VM, to bring the user's session back
// after `vm-screen switch` (#1354). macOS starts it there as a LaunchAgent of the type
// LoginWindow, as root; nothing in the user's session could send keys to that window.
//
//   login-type FOLDER
//
// It does what FOLDER/in/1, 2, ... say, one after the other, and then writes
// FOLDER/out/<n>: `key <code>` presses a key, `text <a-z>` types letters,
// `look all` says which controls the login window has, `press <title>` presses the one with
// that title, and `fill <a-z>` writes into the field for the password. It refuses to run
// outside a VM.

import AppKit
import Foundation

var inVM: Int32 = 0
var size = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &inVM, &size, nil, 0) == 0, inVM == 1 else {
    fputs("This types at the login window, so it runs only in a VM.\n", stderr)
    exit(2)
}
guard CommandLine.arguments.count == 2 else { exit(64) }
let folder = URL(filePath: CommandLine.arguments[1])

/// The US layout, whose codes name positions on the keyboard.
let codes: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16,
    "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
]

func press(_ code: CGKeyCode) {
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
        usleep(40_000)
    }
}

func text(_ element: AXUIElement, _ name: String) -> String {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return "" }
    return value as? String ?? ""
}

func below(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    var value: CFTypeRef?
    guard depth < 12, AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
          let children = value as? [AXUIElement] else { return [] }
    return children.flatMap { [$0] + below($0, depth: depth + 1) }
}

func onScreen() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
}

func windows() -> String {
    Set(onScreen().map { "\($0[kCGWindowOwnerName as String] ?? "?") \($0[kCGWindowOwnerPID as String] ?? 0)" }).sorted().joined(separator: ", ")
}

/// Of every program with a window on this screen, which is the login window's.
func controls() -> [AXUIElement] {
    Set(onScreen().compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }).sorted().flatMap { below(AXUIElementCreateApplication($0)) }
}

/// Never the value of a field for a password.
func describe(_ element: AXUIElement) -> String {
    let isSecret = text(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
    return [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, isSecret ? kAXRoleAttribute : kAXValueAttribute]
        .map { text(element, $0) }.filter { !$0.isEmpty }.joined(separator: "/")
}

func perform(_ line: String) -> String {
    let words = line.split(separator: " ", maxSplits: 1).map(String.init)
    guard words.count == 2 else { return "unreadable" }
    switch words[0] {
    case "key":
        guard let code = CGKeyCode(words[1]) else { return "unreadable" }
        press(code)
    case "text":
        for letter in words[1] {
            guard let code = codes[letter] else { return "no key for a letter" }
            press(code)
        }
    case "look":
        return "windows \(windows()); controls \(controls().map(describe).joined(separator: " | "))"
    case "press":
        let found = controls().filter { one in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { text(one, $0).lowercased() == words[1].lowercased() } }
        guard !found.isEmpty else { return "nothing is called that" }
        return found.map { "\(describe($0)): \(AXUIElementPerformAction($0, kAXPressAction as CFString).rawValue)" }.joined(separator: " | ")
    case "fill":
        guard let field = controls().first(where: { text($0, kAXSubroleAttribute) == kAXSecureTextFieldSubrole }) else { return "no field for a password" }
        let focused = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let filled = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, words[1] as CFString)
        return "focus \(focused.rawValue), value \(filled.rawValue)"
    default: return "unknown"
    }
    return "done"
}

func write(_ text: String, to name: String) {
    try? Data("\(text)\n".utf8).write(to: folder.appending(path: name), options: .atomic)
}

// Started again at each login window, so what has an answer is over.
var number = 1
while FileManager.default.fileExists(atPath: folder.appending(path: "out/\(number)").path) { number += 1 }
write("\(getpid()) may post: \(CGPreflightPostEventAccess())", to: "started")
let end = Date(timeIntervalSinceNow: 900)
while Date() < end {
    if let line = try? String(contentsOf: folder.appending(path: "in/\(number)"), encoding: .utf8), line.hasSuffix("\n") {
        write(perform(line.trimmingCharacters(in: .newlines)), to: "out/\(number)")
        number += 1
    } else {
        usleep(100_000)
    }
}
