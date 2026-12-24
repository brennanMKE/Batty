// PasteRefusalAlert.swift

import SwiftUI

/// Says, as a sheet on the Window that holds the Tab, that a paste was refused
/// or that input was lost with the connection to the helper.
struct PasteRefusalAlert: ViewModifier {
    let windowRuntime: WindowRuntime
    @State private var refusal: PasteRefusal?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .battyPasteRefused).receive(on: DispatchQueue.main)) { note in
                guard let refusal = note.userInfo?["refusal"] as? PasteRefusal, windowRuntime.locate(tabID: refusal.tabID) != nil else { return }
                self.refusal = refusal
            }
            .alert(refusal?.title ?? "", isPresented: isPresented, presenting: refusal) { _ in
                Button("OK") {}
            } message: { refusal in
                Text(refusal.message)
            }
    }

    private var isPresented: Binding<Bool> {
        Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })
    }
}
