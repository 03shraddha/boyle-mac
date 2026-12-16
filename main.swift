// Boyle for Mac
//
// A menu bar app that reads the selected text of any Mac app out loud with
// Sarvam Bulbul TTS. Select text in Slack, Claude, Mail, Preview or any other
// app, then press Control+Option+R.
//
// One file, no dependencies. Build with ./build.sh.

import Cocoa
import Carbon
import AVFoundation
import ServiceManagement

// MARK: - Settings

enum Config {
    static let endpoint = URL(string: "https://api.sarvam.ai/text-to-speech")!
    static let model = "bulbul:v4-flash"
    static let defaultSpeaker = "simran_enhi_customer"
    static let speakers: [(id: String, name: String)] = [
        ("simran_enhi_customer", "Simran (English + Hindi)"),
        ("simran_en_sales", "Simran (English)"),
        ("aparna_en_companion", "Aparna (English)"),
    ]
    static let rates: [Float] = [0.75, 1.0, 1.2, 1.5, 1.75, 2.0]
    static let defaultRate: Float = 1.2
    /// One request holds at most this many characters. Short chunks start
    /// sooner and make Back and Forward steps small.
    static let maxChunkChars = 320
    /// How many chunks to synthesize ahead of the one that is playing.
    static let prefetchAhead = 4
    static let maxParallelRequests = 3
    static let requestTimeout: TimeInterval = 25
    /// Sarvam's guide: retry only 429, 500, 502 and 503, with a wait that
    /// starts at 1 second and doubles. A listener is waiting, so stop at 4 tries.
    static let maxAttempts = 4
    static let retryStatuses: Set<Int> = [429, 500, 502, 503, 504]
}

// MARK: - Log

/// ~/Library/Logs/Boyle.log holds one line per step, to find out why a read
/// failed. It never holds the selected text, only its length.
enum Log {
    private static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Boyle.log")
    private static let queue = DispatchQueue(label: "boyle.log")
    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()

    static func write(_ line: String) {
        let text = "\(stamp.string(from: Date())) \(line)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 300_000 {
                try? fm.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close()
            } else {
                try? Data(text.utf8).write(to: url)
            }
        }
    }
}

enum Prefs {
    private static let d = UserDefaults.standard
    static var speaker: String {
        get { d.string(forKey: "speaker") ?? Config.defaultSpeaker }
        set { d.set(newValue, forKey: "speaker") }
    }
    static var rate: Float {
        get { let r = d.float(forKey: "rate"); return r > 0 ? r : Config.defaultRate }
        set { d.set(newValue, forKey: "rate") }
    }
}

// MARK: - API key

/// The key lives in a file that only this user can read:
/// ~/Library/Application Support/Boyle/sarvam-key
///
/// The Keychain is not used. This app is signed ad hoc, and the Keychain ties
/// access to the exact build, so every rebuild would ask for the login
/// password again.
enum KeyStore {
    private static var file: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Boyle", isDirectory: true)
        return dir.appendingPathComponent("sarvam-key")
    }

    static func read() -> String? {
        guard let s = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let key = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    @discardableResult
    static func write(_ key: String) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try? fm.removeItem(at: file)
            return fm.createFile(atPath: file.path, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
        } catch {
            return false
        }
    }
}

// MARK: - Text: clean and split into chunks

enum TextChunker {
    /// Make copied text readable: drop URLs and markup that a voice would
    /// spell out, and join lines that a PDF or a narrow window broke.
    static func clean(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\r\n", with: "\n")
        // A URL is read as the word "link". Punctuation after it stays.
        s = s.replacingOccurrences(of: "https?://\\S+?(?=[.,;:!?)\\]]*(\\s|$))", with: "link", options: .regularExpression)
        // Slack emoji codes such as :tada:, and emoji characters.
        // A code starts with a letter, so a time such as 10:30:45 stays whole.
        s = s.replacingOccurrences(of: "(?<![\\p{L}\\d]):[a-z][a-z0-9_+\\-]*:(?![\\p{L}\\d])", with: " ", options: .regularExpression)
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !($0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D)
        }))
        // Slack puts a time on its own line, or in brackets, when several
        // messages are copied. "(edited)" and "New" markers are noise too.
        s = s.replacingOccurrences(of: "(?m)^[ \\t]*\\[?\\d{1,2}:\\d{2}(?:[ \u{202F}]?[AaPp][Mm])?\\]?[ \\t]*$", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\[\\d{1,2}:\\d{2}(?:[ \u{202F}]?[AaPp][Mm])?\\]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\(edited\\)", with: " ", options: .regularExpression)
        // "@Dhruv" is read as the name.
        s = s.replacingOccurrences(of: "(?<![\\p{L}\\d])@(?=\\p{L})", with: "", options: .regularExpression)
        // Technical text. A voice cannot say these marks, so write the word
        // that a person would say.
        s = s.replacingOccurrences(of: "(?<=\\d)[ ]?[–—-][ ]?(?=\\d)(?![\\d]{0,3}[-/]\\d)", with: " to ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[~≈](?=\\d)", with: "about ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?<=\\d)[ ]?ms\\b", with: " milliseconds", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\bp(50|75|90|95|99)\\b", with: "P $1", options: .regularExpression)
        s = s.replacingOccurrences(of: " / ", with: ", ")
        s = s.replacingOccurrences(of: "[ ]?(?:->|→|=>)[ ]?", with: " to ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[ ]?(?:>=|≥)[ ]?", with: " at least ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[ ]?(?:<=|≤)[ ]?", with: " at most ", options: .regularExpression)
        // The voice spells "realtime" letter by letter and reads a short
        // lowercase acronym as a word. A colon before a number sounds like a ratio.
        s = s.replacingOccurrences(of: "(?i)\\brealtime\\b", with: "real time", options: .regularExpression)
        for word in ["stt", "asr", "tts", "api", "gpu", "cpu", "llm", "sdk", "url", "grpc", "http", "json", "sql", "vad", "wer", "ttft"] {
            s = s.replacingOccurrences(of: "(?<![\\p{L}\\d])\(word)(s?)(?![\\p{L}\\d])", with: "\(word.uppercased())$1", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "(?<=[\\p{L}\\d)]):[ ]+(?=\\d)", with: ", ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?<=\\d)-(?=\\p{L})", with: " ", options: .regularExpression)
        // model:version, key=value, snake_case, camelCase and path/names
        // become separate words.
        s = s.replacingOccurrences(of: "(?<=\\p{L})[:=](?=[\\p{L}\\d])", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?<=[\\p{L}\\d])[_./](?=\\p{L})(?=\\S*[_/])", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?<=\\p{Ll})(?=\\p{Lu}\\p{Ll})", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[{}\\[\\]<>\\\\^$]+", with: " ", options: .regularExpression)
        // Each list item is its own sentence.
        s = s.replacingOccurrences(of: "\\n[ \\t]*(?:[-•*·]|\\d{1,2}[.)])[ \\t]+", with: "\u{2029}", options: .regularExpression)
        s = s.replacingOccurrences(of: "```", with: " ")
        s = s.replacingOccurrences(of: "[*_`#>|]+", with: " ", options: .regularExpression)
        // A word broken by a hyphen at a line end (common in PDFs).
        s = s.replacingOccurrences(of: "(\\p{L})-\\n(\\p{Ll})", with: "$1$2", options: .regularExpression)
        // A blank line is a paragraph end. A single line end inside a
        // paragraph is only a wrap, unless the line already ends a sentence.
        s = s.replacingOccurrences(of: "\\n[ \\t]*\\n+", with: "\u{2029}", options: .regularExpression)
        s = s.replacingOccurrences(of: "([.!?:;।])\\n", with: "$1\u{2029}", options: .regularExpression)
        // A short line is a chat message or a heading, so its end is a real
        // break. A long line is wrapped text (a PDF), so it joins the next.
        s = s.replacingOccurrences(of: "(?m)^([^\\n\u{2029}]{1,60})\\n", with: "$1\u{2029}", options: .regularExpression)
        s = s.replacingOccurrences(of: "\n", with: " ")
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func chunks(from raw: String) -> [String] {
        let text = clean(raw)
        guard !text.isEmpty else { return [] }

        var sentences: [String] = []
        for paragraph in text.components(separatedBy: "\u{2029}") {
            let p = paragraph.trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty else { continue }
            let ns = p as NSString
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .bySentences) { sub, _, _, _ in
                if let t = sub?.trimmingCharacters(in: .whitespaces), !t.isEmpty { sentences.append(t) }
            }
        }

        var out: [String] = []
        for sentence in sentences {
            for piece in splitLong(sentence) where hasSpeakableText(piece) {
                // Join a very short piece ("Hi Shraddha,") to the next one so
                // the voice does not stop after two words.
                if let last = out.last, last.count < 40, last.count + piece.count + 1 <= Config.maxChunkChars,
                   languageCode(for: last) == languageCode(for: piece) {
                    let ended = last.last.map { ".,;:!?।".contains($0) } ?? true
                    out[out.count - 1] = last + (ended ? " " : ". ") + piece
                } else {
                    out.append(piece)
                }
            }
        }
        return out
    }

    private static func hasSpeakableText(_ s: String) -> Bool {
        s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    /// Cut a sentence that is longer than the limit at a comma, or at a
    /// space when it has no comma in range.
    private static func splitLong(_ s: String) -> [String] {
        guard s.count > Config.maxChunkChars else { return [s] }
        var parts: [String] = []
        var rest = Substring(s)
        while rest.count > Config.maxChunkChars {
            let window = rest.prefix(Config.maxChunkChars)
            let cut = window.lastIndex(where: { ",;:—".contains($0) })
                ?? window.lastIndex(of: " ")
                ?? window.endIndex
            let end = cut == window.endIndex ? cut : rest.index(after: cut)
            let head = rest[rest.startIndex..<end].trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { parts.append(head) }
            rest = rest[end...]
        }
        let tail = rest.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    /// Unicode block of each Indic script, with the Bulbul language code.
    private static let scripts: [(range: ClosedRange<UInt32>, code: String)] = [
        (0x0900...0x097F, "hi-IN"), (0x0980...0x09FF, "bn-IN"), (0x0A00...0x0A7F, "pa-IN"),
        (0x0A80...0x0AFF, "gu-IN"), (0x0B00...0x0B7F, "od-IN"), (0x0B80...0x0BFF, "ta-IN"),
        (0x0C00...0x0C7F, "te-IN"), (0x0C80...0x0CFF, "kn-IN"), (0x0D00...0x0D7F, "ml-IN"),
    ]

    /// Bulbul needs a language code, and the code also guides how it reads
    /// numbers and dates. Text that is mostly in one Indic script gets that
    /// language. Everything else goes as Indian English, which the default
    /// voice reads together with Hindi words.
    static func languageCode(for s: String) -> String {
        var letters = 0
        var counts: [String: Int] = [:]
        for u in s.unicodeScalars where CharacterSet.letters.contains(u) {
            letters += 1
            if u.value >= 0x0900, u.value <= 0x0D7F,
               let hit = scripts.first(where: { $0.range.contains(u.value) }) {
                counts[hit.code, default: 0] += 1
            }
        }
        guard let top = counts.max(by: { $0.value < $1.value }), top.value * 2 > letters else { return "en-IN" }
        return top.key
    }
}

// MARK: - Sarvam TTS

struct TTSError: Error {
    let message: String
}

enum SarvamTTS {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = Config.requestTimeout
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// A message the listener can act on, from the status and Sarvam's error code.
    private static func explain(status: Int, code: String, detail: String) -> String {
        switch (status, code) {
        case (403, _), (401, _), (_, "invalid_api_key_error"):
            return "Sarvam did not accept the API key. Set it again from the menu."
        case (402, _), (_, "insufficient_quota_error"):
            return "The Sarvam account has no credits left. Add credits, then press Play."
        case (_, "seat_budget_exhausted_error"):
            return "The Sarvam spend budget for this seat is used up."
        case (429, _):
            return "Sarvam rate limit reached. Wait a moment, then press Play."
        case (500..., _):
            return "Sarvam is not answering now (HTTP \(status)). Press Play to try again."
        default:
            return "Sarvam returned HTTP \(status). \(detail)"
        }
    }

    /// Calls Sarvam with retries. Returns a function that cancels the call.
    static func synthesize(_ text: String, apiKey: String, speaker: String,
                           completion: @escaping (Result<Data, TTSError>) -> Void) -> () -> Void {
        final class Box { var cancelled = false; var task: URLSessionDataTask? }
        let box = Box()

        func attempt(_ n: Int, speaker: String) {
            var req = URLRequest(url: Config.endpoint)
            req.httpMethod = "POST"
            req.setValue(apiKey, forHTTPHeaderField: "api-subscription-key")
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            let body: [String: Any] = [
                "text": text,
                "language_code": TextChunker.languageCode(for: text),
                "model": Config.model,
                // Sarvam's guide: always send the speaker.
                "speaker": speaker,
                "pace": 1.0,
                "temperature": 0.6,
                "speech_sample_rate": 24000,
                "output_audio_codec": "mp3",
                // Sarvam reads numbers, dates and amounts as words.
                "enable_preprocessing": true,
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            box.task = session.dataTask(with: req) { data, response, error in
                if box.cancelled { return }
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let err = json?["error"] as? [String: Any]
                let code = err?["code"] as? String ?? ""
                let detail = err?["message"] as? String
                    ?? data.flatMap { String(data: $0.prefix(200), encoding: .utf8) } ?? ""

                if status == 200, let audios = json?["audios"] as? [String], let first = audios.first,
                   let audio = Data(base64Encoded: first), !audio.isEmpty {
                    return completion(.success(audio))
                }

                // The saved voice is not in this model any more: use the default voice.
                if status == 400 || status == 422, detail.lowercased().contains("speaker"), speaker != Config.defaultSpeaker {
                    Log.write("tts speaker \(speaker) refused, using default")
                    DispatchQueue.main.async { Prefs.speaker = Config.defaultSpeaker }
                    return attempt(n, speaker: Config.defaultSpeaker)
                }

                // A budget that is used up does not come back with a retry.
                let retryable = (error != nil || Config.retryStatuses.contains(status) || status == 200)
                    && code != "seat_budget_exhausted_error"
                if retryable && n + 1 < Config.maxAttempts {
                    var wait = pow(2.0, Double(n))          // 1 s, 2 s, 4 s
                    if let h = http?.value(forHTTPHeaderField: "Retry-After"), let secs = Double(h) { wait = min(max(secs, 0.5), 15) }
                    wait += Double.random(in: 0...0.3)
                    Log.write("tts retry \(n + 1) status \(status) \(code) wait \(String(format: "%.1f", wait))")
                    DispatchQueue.global().asyncAfter(deadline: .now() + wait) { if !box.cancelled { attempt(n + 1, speaker: speaker) } }
                    return
                }
                if let error = error {
                    Log.write("tts network error \((error as NSError).code)")
                    return completion(.failure(TTSError(message: "Cannot reach Sarvam. Check the internet connection, then press Play.")))
                }
                Log.write("tts failed status \(status) \(code)")
                completion(.failure(TTSError(message: explain(status: status, code: code, detail: detail))))
            }
            box.task?.resume()
        }

        attempt(0, speaker: speaker)
        return {
            box.cancelled = true
            box.task?.cancel()
        }
    }
}

// MARK: - Reader: the queue of chunks and the audio player

final class Reader: NSObject, AVAudioPlayerDelegate {
    enum State { case idle, loading, playing, paused }

    private(set) var chunks: [String] = []
    private(set) var index = 0
    private(set) var state: State = .idle

    /// Called on the main thread when anything the panel shows has changed.
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?
    /// Test hook: one line per state change.
    var onLog: ((String) -> Void)?

    private var audio: [Int: Data] = [:]
    private var inFlight: [Int: () -> Void] = [:]
    private var failed: Set<Int> = []
    private var player: AVAudioPlayer?
    /// Bumped by every new read. A late network answer from an old read
    /// compares its own value with this one and drops itself.
    private var generation = 0
    private var apiKey = ""

    var hasContent: Bool { !chunks.isEmpty }
    var currentText: String { chunks.indices.contains(index) ? chunks[index] : "" }

    func start(text: String, apiKey: String) -> Bool {
        let parts = TextChunker.chunks(from: text)
        guard !parts.isEmpty else { return false }
        reset()
        self.apiKey = apiKey
        chunks = parts
        index = 0
        state = .loading
        Log.write("read start chars \(text.count) chunks \(parts.count)")
        fill()
        startWatchdog()
        onChange?()
        return true
    }

    /// The voice changed in the menu: make the audio after this chunk again.
    func speakerChanged() {
        guard hasContent else { return }
        for (i, cancel) in inFlight where i != index { cancel(); inFlight[i] = nil }
        for i in audio.keys where i > index { audio[i] = nil }
        fill()
    }

    // When the output device changes (AirPods connect or go away), the
    // player can stop without a word. Twice a second, check that a player
    // that should play does play, and start it again from the same position.
    private var watchdog: Timer?
    private var stalledTicks = 0

    private func startWatchdog() {
        watchdog?.invalidate()
        stalledTicks = 0
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkPlayer() }
    }

    private func checkPlayer() {
        guard state == .playing, let p = player, let data = audio[index] else { stalledTicks = 0; return }
        if p.isPlaying { stalledTicks = 0; return }
        stalledTicks += 1
        guard stalledTicks >= 2 else { return }
        stalledTicks = 0
        let position = p.currentTime
        Log.write("player stalled at \(String(format: "%.1f", position)) s, restarting")
        p.delegate = nil
        p.stop()
        guard let fresh = try? AVAudioPlayer(data: data) else { return }
        fresh.delegate = self
        fresh.enableRate = true
        fresh.rate = Prefs.rate
        fresh.currentTime = min(position, max(fresh.duration - 0.05, 0))
        fresh.play()
        player = fresh
    }

    func stop() {
        reset()
        onChange?()
    }

    private func reset() {
        generation += 1
        watchdog?.invalidate()
        watchdog = nil
        inFlight.values.forEach { $0() }
        inFlight.removeAll()
        audio.removeAll()
        failed.removeAll()
        player?.stop()
        player = nil
        chunks = []
        index = 0
        state = .idle
    }

    func togglePause() {
        switch state {
        case .playing:
            player?.pause()
            state = .paused
        case .paused:
            if let p = player {
                p.play()
                state = .playing
            } else {
                // Paused before the audio arrived, or after an error.
                failed.remove(index)
                state = .loading
                fill()
                playIfReady()
            }
        case .loading, .idle:
            break
        }
        onChange?()
    }

    func step(_ delta: Int) {
        guard hasContent else { return }
        let target = min(max(index + delta, 0), chunks.count - 1)
        // Back on the first chunk, or any step to the same chunk, plays it
        // again from its first word.
        jump(to: target)
    }

    private func jump(to target: Int) {
        player?.stop()
        player = nil
        index = target
        failed.remove(target)
        state = .loading
        // Requests far from the new position only waste calls.
        for (i, cancel) in inFlight where i < target || i > target + Config.prefetchAhead {
            cancel()
            inFlight[i] = nil
        }
        fill()
        playIfReady()
        onChange?()
    }

    func setRate(_ rate: Float) {
        Prefs.rate = rate
        player?.rate = rate
        onChange?()
    }

    /// Start requests for the current chunk and the next few.
    private func fill() {
        guard hasContent else { return }
        let last = min(index + Config.prefetchAhead, chunks.count - 1)
        guard index <= last else { return }
        for i in index...last {
            if inFlight.count >= Config.maxParallelRequests { break }
            if audio[i] != nil || inFlight[i] != nil || failed.contains(i) { continue }
            request(i)
        }
    }

    private func request(_ i: Int) {
        let gen = generation
        inFlight[i] = SarvamTTS.synthesize(chunks[i], apiKey: apiKey, speaker: Prefs.speaker) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, gen == self.generation else { return }
                self.inFlight[i] = nil
                switch result {
                case .success(let data):
                    self.audio[i] = data
                    self.trimCache()
                    if i == self.index { self.playIfReady() }
                case .failure(let err):
                    Log.write("chunk \(i + 1) failed")
                    self.failed.insert(i)
                    // Stop on the chunk that failed. Skipping it would hide
                    // text from the listener.
                    if i == self.index, self.state == .loading {
                        self.state = .paused
                        self.onError?(err.message)
                        self.onChange?()
                    }
                }
                self.fill()
            }
        }
    }

    /// Keep audio for a few chunks behind, so Back is instant, and drop the rest.
    private func trimCache() {
        for i in audio.keys where i < index - 3 { audio[i] = nil }
    }

    private func playIfReady() {
        guard state == .loading, let data = audio[index] else { return }
        onLog?("play \(index + 1)/\(chunks.count) bytes \(data.count)")
        do {
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            p.enableRate = true
            p.rate = Prefs.rate
            p.prepareToPlay()
            p.play()
            player = p
            state = .playing
        } catch {
            // Bad audio bytes: drop them, so Play fetches this part again.
            audio[index] = nil
            state = .paused
            Log.write("chunk \(index + 1) audio did not decode")
            onError?("Could not play the audio for this part. Press Play to try again.")
        }
        onChange?()
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        guard p === player else { return }
        player = nil
        if index + 1 < chunks.count {
            index += 1
            state = .loading
            // A chunk that failed while it was fetched ahead gets a new try now.
            failed.remove(index)
            fill()
            playIfReady()
            onChange?()
        } else {
            onLog?("finished")
            stop()
        }
    }
}

// MARK: - Selected text of the frontmost app

enum Selection {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func promptForAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    private static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }

    /// Way 1. Ask the focused element for its selected text. Native Mac apps
    /// (Mail, Notes, Preview, Safari) answer. Nothing touches the clipboard.
    private static func viaAccessibility() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard let focused = attr(system, kAXFocusedUIElementAttribute as String),
              CFGetTypeID(focused) == AXUIElementGetTypeID(),
              let text = attr(focused as! AXUIElement, kAXSelectedTextAttribute as String) as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Way 2. Press the app's own Edit > Copy menu item. Slack and Claude are
    /// Electron apps: they do not answer way 1, but they have this menu item.
    /// No key press is sent, so keys that are still held down do no harm.
    private static func pressCopyMenuItem(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let bar = attr(app, kAXMenuBarAttribute as String), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        // Skip the Apple menu. Edit is one of the first few menus.
        for top in children(bar as! AXUIElement).dropFirst().prefix(7) {
            for menu in children(top) {
                for item in children(menu) {
                    guard (attr(item, kAXMenuItemCmdCharAttribute as String) as? String) == "C",
                          ((attr(item, kAXMenuItemCmdModifiersAttribute as String) as? Int) ?? 0) == 0 else { continue }
                    if (attr(item, kAXEnabledAttribute as String) as? Bool) == false { return false }
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    /// Way 3. Send Command+C as key presses.
    private static func sendCopyKeys() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    /// The hotkey is Control+Option+R. Those keys can still be down when the
    /// handler runs, and a Command+C sent then arrives as Ctrl+Opt+Cmd+C,
    /// which copies nothing. Wait for the keys to come up first.
    private static func whenModifiersReleased(_ work: @escaping () -> Void) {
        var tries = 0
        func check() {
            tries += 1
            let held = CGEventSource.flagsState(.combinedSessionState)
                .intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand])
            if held.isEmpty || tries > 60 { work() }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: check) }
        }
        check()
    }

    /// Wait until the clipboard changes, for at most `seconds`.
    private static func waitForCopy(since before: Int, seconds: Double, done: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(seconds)
        func poll() {
            if NSPasteboard.general.changeCount != before { done(true) }
            else if Date() > deadline { done(false) }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: poll) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: poll)
    }

    /// Ways 2 and 3 use the clipboard. Save its content first and put it back
    /// after, so the user's last copy is not lost.
    private static func viaCopy(pid: pid_t?, completion: @escaping (String?, String) -> Void) {
        let pb = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var copy: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let d = item.data(forType: type) { copy[type] = d } }
            return copy
        }
        let before = pb.changeCount

        func finish(_ changed: Bool, _ way: String) {
            guard changed else { return completion(nil, way) }
            // A big selection can reach the clipboard a moment after the
            // change count moves. Give it one more beat.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
                pb.clearContents()
                if !saved.isEmpty {
                    pb.writeObjects(saved.map { types in
                        let item = NSPasteboardItem()
                        for (type, data) in types { item.setData(data, forType: type) }
                        return item
                    })
                }
                completion((text?.isEmpty ?? true) ? nil : text, way)
            }
        }

        func keys() {
            // A password field turns on secure input. macOS then blocks
            // key presses from other apps.
            if IsSecureEventInputEnabled() { Log.write("selection: secure input is on") }
            whenModifiersReleased {
                sendCopyKeys()
                waitForCopy(since: before, seconds: 1.2) { finish($0, "keys") }
            }
        }

        if let pid = pid, pressCopyMenuItem(pid: pid) {
            waitForCopy(since: before, seconds: 0.6) { changed in
                if changed { finish(true, "menu") } else { keys() }
            }
        } else {
            keys()
        }
    }

    private static var busy = false

    /// Gives the selected text of the frontmost app, or nil when no way worked.
    static func read(completion: @escaping (String?) -> Void) {
        // A second hotkey press while the first is still at work is dropped.
        guard !busy else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let name = front?.localizedName ?? "?"
        if let text = viaAccessibility() {
            Log.write("selection from \(name): accessibility, \(text.count) chars")
            return completion(text)
        }
        busy = true
        let own = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        viaCopy(pid: own ? nil : front?.processIdentifier) { text, way in
            busy = false
            Log.write("selection from \(name): \(way), \(text.map { "\($0.count) chars" } ?? "nothing")")
            completion(text)
        }
    }
}

// MARK: - The floating player panel

/// A borderless panel that never takes keyboard focus, so the app with the
/// selected text stays active.
final class PlayerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class IconButton: NSButton {
    convenience init(symbol: String, tip: String, size: CGFloat = 15, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        toolTip = tip
        setAccessibilityLabel(tip)
        contentTintColor = .labelColor
        setSymbol(symbol, size: size)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 7
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }

    func setSymbol(_ name: String, size: CGFloat = 15) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        image = NSImage(systemSymbolName: name, accessibilityDescription: toolTip)?.withSymbolConfiguration(cfg)
    }

    // Press feedback: the button dims for as long as the mouse is down.
    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        super.mouseDown(with: event)
        layer?.backgroundColor = nil
    }
}

final class PlayerController {
    private let reader: Reader
    private let panel: PlayerPanel
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private var playButton: IconButton!
    private var rateButton: NSButton!
    private let spinner = NSProgressIndicator()
    private var hideMessageWork: DispatchWorkItem?
    private var placed = false

    init(reader: Reader) {
        self.reader = reader
        panel = PlayerPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 132),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        buildViews()
    }

    private func buildViews() {
        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 14
        blur.layer?.masksToBounds = true
        panel.contentView = blur

        textLabel.font = .systemFont(ofSize: 13)
        textLabel.textColor = .labelColor
        textLabel.maximumNumberOfLines = 3
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.cell?.truncatesLastVisibleLine = true
        textLabel.preferredMaxLayoutWidth = 332
        messageLabel.preferredMaxLayoutWidth = 332
        textLabel.isSelectable = false

        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.textColor = .systemOrange
        messageLabel.maximumNumberOfLines = 3
        messageLabel.isHidden = true

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .secondaryLabelColor

        let back = IconButton(symbol: "backward.end.fill", tip: "Back one sentence", size: 12, target: self, action: #selector(backTapped))
        playButton = IconButton(symbol: "pause.fill", tip: "Pause", size: 16, target: self, action: #selector(playTapped))
        let forward = IconButton(symbol: "forward.end.fill", tip: "Forward one sentence", size: 12, target: self, action: #selector(forwardTapped))
        let close = IconButton(symbol: "xmark", tip: "Stop and close", size: 11, target: self, action: #selector(closeTapped))
        close.contentTintColor = .secondaryLabelColor

        rateButton = NSButton(title: "", target: self, action: #selector(rateTapped))
        rateButton.isBordered = false
        rateButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        rateButton.contentTintColor = .secondaryLabelColor
        rateButton.toolTip = "Change speed"
        rateButton.translatesAutoresizingMaskIntoConstraints = false
        rateButton.widthAnchor.constraint(equalToConstant: 46).isActive = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let controls = NSStackView(views: [back, playButton, forward, spinner])
        controls.spacing = 4
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottom = NSStackView(views: [controls, spacer, countLabel, rateButton, close])
        bottom.spacing = 8
        bottom.alignment = .centerY

        let column = NSStackView(views: [textLabel, messageLabel, bottom])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        column.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 10, right: 12)
        column.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            column.topAnchor.constraint(equalTo: blur.topAnchor),
            column.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            blur.widthAnchor.constraint(equalToConstant: 360),
            bottom.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -28),
            textLabel.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -28),
            messageLabel.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -28),
        ])
    }

    @objc private func backTapped() { reader.step(-1) }
    @objc private func forwardTapped() { reader.step(1) }
    @objc private func playTapped() { reader.togglePause() }
    @objc private func closeTapped() { reader.stop() }
    @objc private func rateTapped() {
        let rates = Config.rates
        let i = rates.firstIndex(where: { abs($0 - Prefs.rate) < 0.01 }) ?? 1
        reader.setRate(rates[(i + 1) % rates.count])
    }

    /// Show a short message in the panel, for example an API error. It also
    /// opens the panel when no read is active ("Select some text first").
    func showMessage(_ text: String, seconds: TimeInterval = 6) {
        hideMessageWork?.cancel()
        messageLabel.stringValue = text
        messageLabel.isHidden = false
        refresh(forceVisible: true)
        let work = DispatchWorkItem { [weak self] in
            self?.messageLabel.isHidden = true
            self?.refresh()
        }
        hideMessageWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func refresh(forceVisible: Bool = false) {
        let active = reader.hasContent
        let showing = active || !messageLabel.isHidden || forceVisible
        guard showing else {
            panel.orderOut(nil)
            return
        }

        textLabel.stringValue = reader.currentText
        textLabel.isHidden = !active
        countLabel.stringValue = active ? "\(reader.index + 1) of \(reader.chunks.count)" : ""
        rateButton.title = Self.rateTitle(Prefs.rate)
        playButton.isEnabled = active
        switch reader.state {
        case .playing:
            playButton.setSymbol("pause.fill", size: 16)
            playButton.toolTip = "Pause"
            spinner.stopAnimation(nil)
        case .paused:
            playButton.setSymbol("play.fill", size: 16)
            playButton.toolTip = "Play"
            spinner.stopAnimation(nil)
        case .loading:
            playButton.setSymbol("pause.fill", size: 16)
            spinner.startAnimation(nil)
        case .idle:
            spinner.stopAnimation(nil)
        }

        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 360, height: 120)
        var frame = panel.frame
        // Grow downward: the top edge stays where the user put the panel.
        let top = frame.maxY
        frame.size = size
        if !placed, let screen = NSScreen.main {
            let v = screen.visibleFrame
            frame.origin = NSPoint(x: v.maxX - size.width - 16, y: v.maxY - size.height - 12)
            placed = true
        } else {
            frame.origin.y = top - size.height
        }
        panel.setFrame(frame, display: true)
        // No open animation: the hotkey opens this panel many times a day.
        panel.orderFrontRegardless()
    }

    static func rateTitle(_ rate: Float) -> String {
        let s = String(format: "%.2f", rate).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        return (s.hasSuffix(".") ? String(s.dropLast()) : s) + "×"
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let reader = Reader()
    private var player: PlayerController!
    private var hotKeys: [EventHotKeyRef?] = []
    /// Hotkeys that another app already holds. The menu still works for them.
    private var takenHotKeys: [String] = []
    /// The app the user worked in last. A click on the Dock icon makes Boyle
    /// the front app, so the selection must be read from this one.
    private var lastApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ note: Notification) {
        player = PlayerController(reader: reader)
        reader.onChange = { [weak self] in
            self?.player.refresh()
            self?.updateIcon()
        }
        reader.onError = { [weak self] message in self?.player.showMessage(message) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        registerHotKeys()
        lastApp = NSWorkspace.shared.frontmostApplication
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                self?.lastApp = app
            }
        }
        Log.write("launch, accessibility \(Selection.isTrusted ? "on" : "off"), key \(KeyStore.read() == nil ? "missing" : "set"), hotkeys taken: \(takenHotKeys)")
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        // `Boyle --say "text"` starts a read at launch. Used to test the audio
        // path without a selection.
        if let i = CommandLine.arguments.firstIndex(of: "--say"), CommandLine.arguments.count > i + 1,
           let key = KeyStore.read() {
            _ = reader.start(text: CommandLine.arguments[i + 1], apiKey: key)
            reader.onLog = { line in print(line); fflush(stdout) }
            return
        }

        if !Selection.isTrusted { Selection.promptForAccess() }
        if KeyStore.read() == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.askForKey() }
        }
    }

    private func updateIcon() {
        let name = reader.state == .playing || reader.state == .loading ? "speaker.wave.2.fill" : "speaker.wave.2"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Boyle")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    // The menu is rebuilt each time it opens, so its items match the state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, key: String = "", mods: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = mods
            item.target = self
            menu.addItem(item)
            return item
        }

        _ = add("Read Selected Text", #selector(readSelection), key: "r", mods: [.control, .option])
        _ = add("Read Clipboard", #selector(readClipboard), key: "c", mods: [.control, .option])
        if reader.hasContent {
            _ = add(reader.state == .paused ? "Play" : "Pause", #selector(togglePause), key: "p", mods: [.control, .option])
            _ = add("Stop", #selector(stopReading))
        }
        menu.addItem(.separator())

        let voice = add("Voice", nil)
        voice.submenu = NSMenu()
        for s in Config.speakers {
            let item = NSMenuItem(title: s.name, action: #selector(pickSpeaker(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s.id
            item.state = Prefs.speaker == s.id ? .on : .off
            voice.submenu?.addItem(item)
        }

        let speed = add("Speed", nil)
        speed.submenu = NSMenu()
        for r in Config.rates {
            let item = NSMenuItem(title: PlayerController.rateTitle(r), action: #selector(pickRate(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = r
            item.state = abs(Prefs.rate - r) < 0.01 ? .on : .off
            speed.submenu?.addItem(item)
        }

        menu.addItem(.separator())
        if !Selection.isTrusted {
            _ = add("Allow Accessibility Access…", #selector(openAccessibilitySettings))
        }
        if !takenHotKeys.isEmpty {
            _ = add("Another app uses \(takenHotKeys.joined(separator: ", ")). Use this menu.", nil)
        }
        _ = add(KeyStore.read() == nil ? "Set Sarvam API Key…" : "Change Sarvam API Key…", #selector(askForKey))
        let login = add("Start at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        _ = add("Quit Boyle", #selector(quit), key: "q", mods: [.command])
    }

    // MARK: Actions

    @objc func readSelection() {
        guard let key = KeyStore.read() else { return askForKey() }
        guard Selection.isTrusted else {
            // Without Accessibility access Boyle cannot copy for the user.
            // The clipboard needs no permission, so offer that way.
            player.showMessage("Boyle needs Accessibility access to read a selection. Turn it on in System Settings. Until then: copy the text with Command+C, then press Control+Option+C.", seconds: 9)
            Selection.promptForAccess()
            return
        }
        Selection.read { [weak self] text in
            guard let self = self else { return }
            guard let text = text else {
                let secure = IsSecureEventInputEnabled()
                self.player.showMessage(secure
                    ? "A password field blocks Boyle now. Copy the text with Command+C, then press Control+Option+C."
                    : "No selected text found. Select text and press Control+Option+R. If that fails, copy it and press Control+Option+C.",
                    seconds: 6)
                return
            }
            if !self.reader.start(text: text, apiKey: key) {
                self.player.showMessage("That selection has no words to read.", seconds: 4)
            }
        }
    }

    /// Works with no permission at all: the user copies, Boyle reads.
    @objc func readClipboard() {
        guard let key = KeyStore.read() else { return askForKey() }
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            player.showMessage("The clipboard has no text. Copy some text with Command+C first.", seconds: 4)
            return
        }
        Log.write("read clipboard, \(text.count) chars")
        if !reader.start(text: text, apiKey: key) {
            player.showMessage("The clipboard has no words to read.", seconds: 4)
        }
    }

    /// A click on the Dock icon while Boyle runs: go back to the app the user
    /// was in, then read its selection.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let app = lastApp, !app.isTerminated {
            app.activate(options: [])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.readSelection() }
        } else {
            player.showMessage("Select text in any app, then press Control+Option+R.", seconds: 5)
        }
        return false
    }

    @objc func togglePause() { reader.togglePause() }
    @objc func stopReading() { reader.stop() }

    @objc func pickSpeaker(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String, id != Prefs.speaker {
            Prefs.speaker = id
            reader.speakerChanged()
        }
    }

    @objc func pickRate(_ sender: NSMenuItem) {
        if let r = sender.representedObject as? Float { reader.setRate(r) }
    }

    @objc func openAccessibilitySettings() {
        Selection.promptForAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func askForKey() {
        let alert = NSAlert()
        alert.messageText = "Sarvam API key"
        alert.informativeText = "Boyle sends the selected text to Sarvam to make the audio. The key stays on this Mac, in a file only you can read."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "Paste your key"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { KeyStore.write(key) }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            player.showMessage("Could not change the login setting: \(error.localizedDescription)")
        }
    }

    @objc func quit() { NSApp.terminate(nil) }

    // MARK: Services menu ("Read Aloud with Boyle" in the right-click menu)

    @objc func readAloudService(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pboard.string(forType: .string) else { return }
        guard let key = KeyStore.read() else { return askForKey() }
        if !reader.start(text: text, apiKey: key) {
            player.showMessage("That selection has no text to read.", seconds: 4)
        }
    }

    // MARK: Global hotkeys

    private func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let app = Unmanaged<AppDelegate>.fromOpaque(userData!).takeUnretainedValue()
            DispatchQueue.main.async {
                switch id.id {
                case 1: app.readSelection()
                case 2: app.togglePause()
                default: app.readClipboard()
                }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)

        let signature: OSType = 0x424F594C // "BOYL"
        for (id, key, name) in [(UInt32(1), kVK_ANSI_R, "⌃⌥R"), (UInt32(2), kVK_ANSI_P, "⌃⌥P"), (UInt32(3), kVK_ANSI_C, "⌃⌥C")] {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey),
                                             EventHotKeyID(signature: signature, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status != noErr { takenHotKeys.append(name) }
            hotKeys.append(ref)
        }
    }
}

// MARK: - Entry point

let arguments = CommandLine.arguments

// `Boyle --import-key` copies SARVAM_API_KEY from the environment into
// the key file and exits. The key is never printed.
if arguments.contains("--import-key") {
    guard let key = ProcessInfo.processInfo.environment["SARVAM_API_KEY"], !key.isEmpty else {
        FileHandle.standardError.write(Data("SARVAM_API_KEY is not set in this shell.\n".utf8))
        exit(1)
    }
    print(KeyStore.write(key) ? "Key saved." : "Could not save the key.")
    exit(0)
}

// `Boyle --chunks` prints how the text on stdin is split. Used by the tests.
if arguments.contains("--chunks") {
    let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
    for (i, c) in TextChunker.chunks(from: input).enumerated() {
        print("\(i + 1) [\(TextChunker.languageCode(for: c)) \(c.count)] \(c)")
    }
    exit(0)
}

// A second copy would fight the first for the hotkeys. Keep the one that runs.
if !arguments.contains("--say"),
   NSRunningApplication.runningApplications(withBundleIdentifier: "local.boyle")
    .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
