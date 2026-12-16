import Foundation
import Testing
@testable import FreefallClient

/// plazatm fork: the Jarvis voice engine runs a local `jarvis-voice` command.
/// A stub script stands in for it; no audio plays.
@Suite struct JarvisSpeechTests {
    /// A temporary folder holding a stub `jarvis-voice` that appends each line
    /// to a log after `delay` seconds.
    func stub(delay: Double = 0) throws -> (dir: String, cmd: String, log: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("jv-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir)
        let log = dir + "/log.txt", cmd = dir + "/jarvis-voice"
        try "#!/bin/sh\nsleep \(delay)\nprintf '%s|%s|%s\\n' \"$1\" \"$2\" \"$3\" >> '\(log)'\n"
            .write(toFile: cmd, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cmd)
        return (dir, cmd, log)
    }

    func lines(_ log: String) -> [String] {
        ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func wait(_ ok: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !ok() && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
    }

    @Test func linesPlayInOrderOneAtATime() throws {
        let s = try stub(delay: 0.1)
        let e = JarvisSpeech(command: s.cmd)
        e.speak("First, sir.")
        e.speak("-a line starting with a dash")
        e.speak("   ")
        wait { lines(s.log).count == 2 }
        #expect(lines(s.log) == ["say|--|First, sir.", "say|--|-a line starting with a dash"])
    }

    @Test func stopDropsWhatIsQueued() throws {
        let s = try stub(delay: 0.5)
        let e = JarvisSpeech(command: s.cmd)
        e.speak("one")
        e.speak("two")
        e.speak("three")
        Thread.sleep(forTimeInterval: 0.1)
        e.stop()  // ends "one" mid-line; "two" and "three" never start
        e.speak("four")
        wait { lines(s.log).contains { $0.hasSuffix("four") } }
        Thread.sleep(forTimeInterval: 0.2)
        #expect(lines(s.log) == ["say|--|four"])
    }

    @Test func commandComesFromTheJarvisAppAndMustBeTrusted() throws {
        let s = try stub()
        let plist = s.dir + "/Info.plist"
        try (["JarvisVoiceCommand": s.cmd] as NSDictionary).write(to: URL(fileURLWithPath: plist))
        #expect(JarvisSpeech.command(plists: [plist]) == s.cmd)
        // Anyone could swap a world-writable command: refused.
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: s.cmd)
        #expect(JarvisSpeech.command(plists: [plist]) == nil)
        #expect(JarvisSpeech.command(plists: [s.dir + "/missing.plist"]) == nil)
        #expect(!JarvisSpeech.trusted("relative/jarvis-voice"))
    }

    @Test func withoutJarvisTheOnDeviceVoiceSpeaks() {
        let e = Speech.make(SpeechSettings(enabled: true, engine: .jarvis), openAIKey: { nil })
        #expect(e != nil)
        if JarvisSpeech.command() == nil { #expect(e?.name != "jarvis") }
    }
}
