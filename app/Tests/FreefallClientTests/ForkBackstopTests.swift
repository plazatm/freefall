import Testing
@testable import FreefallClient
@testable import FreefallCore

/// plazatm fork: the client refuses send shortcuts, password typing and drags
/// onto the Dock unless the user approved that command in the pill.
@Suite struct ForkBackstopTests {
    func refusal(_ cmd: Command, held: [String] = [], _ b: Executor.Backstop,
                 secure: Bool = false, dock: Bool = false) -> String? {
        Executor.backstopRefusal(cmd, held: held, backstop: b, focusedSecure: { secure }, dragEndsOnDock: { dock })
    }

    @Test func sendShortcutsNeedApproval() {
        #expect(refusal(.press(keys: ["cmd", "return"]), .armed) == Executor.backstopSendRefused)
        #expect(refusal(.press(keys: ["cmd", "shift", "return"]), .armed) == Executor.backstopSendRefused)
        #expect(refusal(.press(keys: ["return"]), held: ["cmd"], .armed) == Executor.backstopSendRefused)
        #expect(refusal(.press(keys: ["cmd", "shift", "d"]), .armed) == Executor.backstopSendRefused)
        #expect(refusal(.press(keys: ["cmd", "return"]), .approved) == nil)
        #expect(refusal(.press(keys: ["cmd", "return"]), .off) == nil)
        #expect(refusal(.press(keys: ["return"]), .armed) == nil)
        #expect(refusal(.press(keys: ["cmd", "t"]), .armed) == nil)
    }

    @Test func passwordTypingNeedsApproval() {
        #expect(refusal(.type(text: "hunter2"), .armed, secure: true) == Executor.backstopSecureRefused)
        #expect(refusal(.typeElement(n: 3, text: "x"), .armed, secure: true) == Executor.backstopSecureRefused)
        #expect(refusal(.type(text: "hello"), .armed, secure: false) == nil)
        #expect(refusal(.type(text: "hunter2"), .approved, secure: true) == nil)
    }

    @Test func dragsOntoTheDockNeedApproval() {
        let drag = Command.drag(x1: 1, y1: 1, x2: 2, y2: 2)
        #expect(refusal(drag, .armed, dock: true) == Executor.backstopDockRefused)
        #expect(refusal(drag, .armed, dock: false) == nil)
        #expect(refusal(drag, .approved, dock: true) == nil)
    }
}
