import AVFoundation
import Foundation

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is the on-device voice (AVSpeechSynthesizer): no key,
/// no network. The optional cloud voice uses the OpenAI key the app already
/// keeps for the brain, streams PCM and starts playing on the first chunk.
/// It is off by default and falls back to the on-device voice without a key.
/// `stop()` silences either engine at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case system  // on-device, default
        case openai  // cloud, optional
        case jarvis  // plazatm fork: the local Jarvis neural voice (JarvisSpeech)
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .system
    /// On-device: an AVSpeechSynthesisVoice identifier (nil = the system
    /// voice for the user's language). Cloud: an OpenAI voice name.
    public var voice: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5

    public init(enabled: Bool = false, engine: Engine = .system, voice: String? = nil, rate: Double = 0.5) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.rate = rate
    }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. The cloud
    /// voice needs an OpenAI key; without one the on-device voice speaks.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        if s.engine == .jarvis, let command = JarvisSpeech.command() {
            return JarvisSpeech(command: command, fallback: local)
        }
        if s.engine == .openai, let key = openAIKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? "alloy"
            return OpenAISpeech(key: key, voice: voice, rate: s.rate, fallback: local)
        }
        return local
    }
}

// MARK: - On-device

public final class SystemSpeech: SpeechEngine {
    public let name = "system"
    let synth = AVSpeechSynthesizer()
    let voice: AVSpeechSynthesisVoice?
    let rate: Float

    public init(voice: String? = nil, rate: Double = 0.5) {
        self.voice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    public func stop() { synth.stopSpeaking(at: .immediate) }

    /// Installed voices for the Settings picker: (identifier, "Name (language)").
    public static var voices: [(id: String, name: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
    }
}

// MARK: - Cloud (OpenAI), streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

public final class OpenAISpeech: SpeechEngine {
    public let name = "openai"
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let key: String
    let voice: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public init(key: String, voice: String = "alloy", rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                fallback: SpeechEngine? = nil, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        self.key = key
        self.voice = voice
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = pow(2, (min(1, max(0, rate)) - 0.5) * 2)
        self.sink = sink
        self.fallback = fallback
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: Self.endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": Self.model, "input": text, "voice": voice, "response_format": "pcm",
                                   "speed": (speed * 100).rounded() / 100]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        sink.flush()
        fallback?.stop()
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            var played = false
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        sink.play(pending.prefix(Self.chunkBytes))
                        pending.removeFirst(Self.chunkBytes)
                        played = true
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 { sink.play(pending.prefix(even)); played = true }
            } catch {
                guard current(gen) else { return }
                onError?("cloud voice failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}


// MARK: - Jarvis (plazatm fork)

/// The local Jarvis voice (github.com/plazatm/skydive-jarvis-voice): a warm
/// on-device neural voice (George or Daniel, chosen in the Jarvis menu). Each
/// line runs `jarvis-voice say -- <line>`, one at a time, so lines never talk
/// over each other; `stop()` drops the queue and ends the line playing (the
/// CLI stops its audio on SIGTERM). No network, no key. The command comes from
/// the installed Jarvis app's Info.plist (`JarvisVoiceCommand`) and must be an
/// executable that only you or root can change; otherwise the on-device voice
/// speaks instead.
public final class JarvisSpeech: SpeechEngine {
    public let name = "jarvis"
    let command: String
    let fallback: SpeechEngine?
    let lock = NSLock()
    var queue: [String] = []
    var running: Process?
    var busy = false
    var stops = 0  // a line taken before a stop() is not started after it
    let work = DispatchQueue(label: "ai.freefall.jarvis-voice")
    public var onError: ((String) -> Void)?

    public init(command: String, fallback: SpeechEngine? = nil) {
        self.command = command
        self.fallback = fallback
    }

    /// Where the Jarvis app keeps its voice command, newest install first.
    public static var appPlists: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/Applications/Jarvis.app/Contents/Info.plist", "/Applications/Jarvis.app/Contents/Info.plist"]
    }

    /// The trusted `jarvis-voice` command, or nil.
    public static func command(plists: [String] = appPlists) -> String? {
        for path in plists {
            guard let d = NSDictionary(contentsOfFile: path), let cmd = d["JarvisVoiceCommand"] as? String else { continue }
            if trusted(cmd) { return cmd }
        }
        return nil
    }

    /// Absolute, executable, and neither it, its target nor their folders can
    /// be changed by anyone but you or root.
    static func trusted(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let fm = FileManager.default
        let real = (path as NSString).resolvingSymlinksInPath
        guard fm.isExecutableFile(atPath: real) else { return false }
        for p in Set([path, real, (path as NSString).deletingLastPathComponent, (real as NSString).deletingLastPathComponent]) {
            guard let a = try? fm.attributesOfItem(atPath: p),
                  let owner = (a[.ownerAccountID] as? NSNumber)?.uint32Value,
                  let perms = (a[.posixPermissions] as? NSNumber)?.uint16Value else { return false }
            if owner != 0 && owner != getuid() { return false }
            if perms & 0o022 != 0 { return false }  // group- or world-writable
        }
        return true
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = !busy
        busy = true
        lock.unlock()
        if start { work.async { [weak self] in self?.drain() } }
    }

    public func stop() {
        lock.lock()
        stops += 1
        queue.removeAll()
        let p = running
        running = nil
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
        fallback?.stop()
    }

    /// The next line, or nil (and idle) when the queue is empty.
    func next() -> (line: String, stops: Int)? {
        lock.lock()
        defer { lock.unlock() }
        if queue.isEmpty {
            busy = false
            return nil
        }
        return (queue.removeFirst(), stops)
    }

    func process(for line: String) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: command)
        p.arguments = ["say", "--", line]
        // A trimmed environment: the voice needs no keys.
        let env = ProcessInfo.processInfo.environment
        var trimmed = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"]
        for k in ["HOME", "LANG", "LC_ALL", "TMPDIR", "USER"] { if let v = env[k] { trimmed[k] = v } }
        p.environment = trimmed
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }

    /// One line at a time, in order. A stop() ends the line playing and
    /// empties the queue; lines spoken after it play as usual.
    func drain() {
        while let (line, taken) = next() {
            let p = process(for: line)
            lock.lock()
            guard stops == taken else { lock.unlock(); continue }
            running = p
            lock.unlock()
            do {
                try p.run()
                p.waitUntilExit()
            } catch {
                onError?("Jarvis voice failed to start; using the on-device voice")
                fallback?.speak(line)
            }
            lock.lock()
            if running === p { running = nil }
            lock.unlock()
        }
    }
}
