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
import CryptoKit

// MARK: - Settings

enum Config {
    static let endpoint = URL(string: "https://api.sarvam.ai/text-to-speech")!
    static let model = "bulbul:v4-flash"
    static let defaultSpeaker = "simran_enhi_customer"
    static let speakers: [(id: String, name: String)] = [
        ("simran_enhi_customer", "Simran · English + Hindi"),
        ("simran_en_narration", "Simran · Narration"),
        ("shubh_en_audiobook", "Shubh · Audiobook"),
        ("shubh_en_narration", "Shubh · Narration"),
        ("ishita_en_stories", "Ishita · Stories"),
        ("aditi_en_stories", "Aditi · Stories"),
        ("sarang_en_narration", "Sarang · Narration"),
        ("girish_en_documentary", "Girish · Documentary"),
        ("amelia_en_conversational", "Amelia · Conversational"),
        ("aparna_en_companion", "Aparna · Companion"),
        ("simran_en_sales", "Simran · Sales"),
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

/// Flags for a test run from the command line. `--say "text"` or
/// `--say-file path` starts a read at launch and prints one line per step.
enum Test {
    static let args = CommandLine.arguments
    static let active = args.contains("--say") || args.contains("--say-file")
    static let mute = args.contains("--mute")
    private static let began = Date()

    static func value(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), args.count > i + 1 else { return nil }
        return args[i + 1]
    }

    static func trace(_ line: String) {
        guard active else { return }
        print(String(format: "%6.2f ", Date().timeIntervalSince(began)) + line)
        fflush(stdout)
    }
}

enum Prefs {
    /// A test run keeps its own settings, so it cannot change the user's.
    private static let d: UserDefaults = Test.active ? (UserDefaults(suiteName: "local.boyle.test") ?? .standard) : .standard

    private static func flag(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }

    static var speaker: String {
        get { d.string(forKey: "speaker") ?? Config.defaultSpeaker }
        set { d.set(newValue, forKey: "speaker") }
    }
    static var rate: Float {
        get { let r = d.float(forKey: "rate"); return r > 0 ? r : Config.defaultRate }
        set { d.set(newValue, forKey: "rate") }
    }
    /// The text scrolls to keep the sentence that plays in view.
    static var follow: Bool {
        get { flag("follow", true) }
        set { d.set(newValue, forKey: "follow") }
    }
    /// The line that plays stays in the middle of the text view.
    static var centered: Bool {
        get { flag("centered", false) }
        set { d.set(newValue, forKey: "centered") }
    }
    /// Fetch audio for the next few chunks before they are needed.
    static var prepare: Bool {
        get { flag("prepare", true) }
        set { d.set(newValue, forKey: "prepare") }
    }
    /// Keep chunk audio on disk.
    static var saveAudio: Bool {
        get { flag("saveAudio", true) }
        set { d.set(newValue, forKey: "saveAudio") }
    }
    static var palette: Int {
        get { d.integer(forKey: "palette") }
        set { d.set(newValue, forKey: "palette") }
    }
    /// The last read: a hash of its text and the chunk it reached.
    static var resumeHash: String {
        get { d.string(forKey: "resumeHash") ?? "" }
        set { d.set(newValue, forKey: "resumeHash") }
    }
    static var resumeIndex: Int {
        get { d.integer(forKey: "resumeIndex") }
        set { d.set(newValue, forKey: "resumeIndex") }
    }
    /// Characters per second of the voice at 1x, learned from past audio.
    static var charsPerSecond: Double {
        get { let v = d.double(forKey: "charsPerSecond"); return v > 0 ? v : 14.5 }
        set { d.set(newValue, forKey: "charsPerSecond") }
    }
    static func resetForTest() { d.removePersistentDomain(forName: "local.boyle.test") }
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

// MARK: - Audio on disk

/// Chunk audio saved in ~/Library/Caches/Boyle/, so the same text plays again
/// with no network call. A file name is a hash, so no text reaches the disk
/// in readable form.
enum AudioCache {
    static let maxBytes = 200 * 1024 * 1024
    static let maxAge: TimeInterval = 30 * 24 * 3600
    private static let queue = DispatchQueue(label: "boyle.cache", qos: .utility)

    static let dir: URL = {
        if let path = Test.value("--cache-dir") { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Boyle", isDirectory: true)
    }()

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Everything that changes the sound is part of the key.
    static func key(text: String, speaker: String) -> String {
        hash([Config.model, speaker, TextChunker.languageCode(for: text), text].joined(separator: "\u{0}"))
    }

    private static func file(_ key: String) -> URL { dir.appendingPathComponent(key + ".mp3") }

    static func read(_ key: String) -> Data? {
        let url = file(key)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        // A new date keeps audio that is in use away from the size prune.
        queue.async { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
        return data
    }

    static func write(_ key: String, _ data: Data) {
        queue.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: file(key), options: .atomic)
        }
    }

    static func remove(_ key: String) {
        queue.async { try? FileManager.default.removeItem(at: file(key)) }
    }

    /// Runs at launch: drop files older than 30 days, then the oldest files
    /// until the folder is under 200 MB.
    static func prune() {
        queue.async {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
            let cutoff = Date().addingTimeInterval(-maxAge)
            var kept: [(url: URL, date: Date, size: Int)] = []
            var removed = 0
            for f in files where f.pathExtension == "mp3" {
                let v = try? f.resourceValues(forKeys: Set(keys))
                let date = v?.contentModificationDate ?? Date()
                if date < cutoff { try? fm.removeItem(at: f); removed += 1 }
                else { kept.append((f, date, v?.fileSize ?? 0)) }
            }
            var total = kept.reduce(0) { $0 + $1.size }
            for item in kept.sorted(by: { $0.date < $1.date }) where total > maxBytes {
                try? fm.removeItem(at: item.url)
                total -= item.size
                removed += 1
            }
            let line = "cache prune: removed \(removed) of \(files.count) files, \(total / 1024) KB left"
            Log.write(line)
            Test.trace(line)
        }
    }
}

// MARK: - Reader: the queue of chunks and the audio player

final class Reader: NSObject, AVAudioPlayerDelegate {
    enum State { case idle, loading, playing, paused }

    private(set) var chunks: [String] = []
    private(set) var index = 0
    private(set) var state: State = .idle
    /// Bumped by every new read, so the panel knows when the text is new.
    private(set) var readID = 0
    /// Name of the app the text came from, when known.
    private(set) var source: String?
    /// All chunks joined with one space. The panel shows this text.
    private(set) var transcript = ""
    /// Where each chunk sits in `transcript` (UTF-16 units, as AppKit counts).
    private(set) var chunkRanges: [NSRange] = []
    /// Characters in all chunks before chunk i.
    private var charsBefore: [Int] = []
    private(set) var totalChars = 0
    /// True when this read started at a saved position of the same text.
    private(set) var resumed = false

    /// Called on the main thread when anything the panel shows has changed.
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?

    private var audio: [Int: Data] = [:]
    private var inFlight: [Int: () -> Void] = [:]
    private var failed: Set<Int> = []
    private var player: AVAudioPlayer?
    /// Bumped by every new read. A late network answer from an old read
    /// compares its own value with this one and drops itself.
    private var generation = 0
    private var apiKey = ""
    private var textHash = ""
    /// Where in the next chunk to start (0 to 1). Set by a click on a word or
    /// a slider move, and used when the audio of that chunk is ready.
    private var pendingFraction: Double?

    // Speaking speed, learned from the audio that arrived: characters per
    // second at 1x. The "min left" label needs it.
    private var measured: Set<Int> = []
    private var measuredChars = 0.0
    private var measuredSeconds = 0.0

    var hasContent: Bool { !chunks.isEmpty }
    var currentText: String { chunks.indices.contains(index) ? chunks[index] : "" }

    func start(text: String, apiKey: String, source: String? = nil) -> Bool {
        let parts = TextChunker.chunks(from: text)
        guard !parts.isEmpty else { return false }
        reset()
        readID += 1
        self.apiKey = apiKey
        self.source = source
        chunks = parts
        var location = 0
        for p in parts {
            let n = (p as NSString).length
            chunkRanges.append(NSRange(location: location, length: n))
            charsBefore.append(totalChars)
            totalChars += n
            location += n + 1
        }
        transcript = parts.joined(separator: " ")
        textHash = AudioCache.hash(parts.joined(separator: "\n"))
        // The same text as last time starts at the chunk where it stopped.
        if Prefs.resumeHash == textHash, (1..<parts.count).contains(Prefs.resumeIndex) {
            index = Prefs.resumeIndex
            resumed = true
        }
        saveResume()
        state = .loading
        Log.write("read start chars \(text.count) chunks \(parts.count) at \(index + 1)")
        Test.trace("start chunks \(parts.count) chars \(totalChars) index \(index + 1) resumed \(resumed) source \(source ?? "none")")
        startWatchdog()
        fill()
        onChange?()
        return true
    }

    private func saveResume() {
        Prefs.resumeHash = textHash
        Prefs.resumeIndex = index
    }

    /// The voice changed: make the audio after this chunk again.
    func speakerChanged() {
        guard hasContent else { onChange?(); return }
        for (i, cancel) in inFlight where i != index { cancel(); inFlight[i] = nil }
        for i in audio.keys where i > index { audio[i] = nil }
        Test.trace("voice \(Prefs.speaker), audio after chunk \(index + 1) dropped")
        fill()
        onChange?()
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
        guard let fresh = makePlayer(data) else { return }
        fresh.currentTime = min(position, max(fresh.duration - 0.05, 0))
        fresh.play()
        player = fresh
    }

    private func makePlayer(_ data: Data) -> AVAudioPlayer? {
        guard let p = try? AVAudioPlayer(data: data) else { return nil }
        p.delegate = self
        p.enableRate = true
        p.rate = Prefs.rate
        if Test.mute { p.volume = 0 }
        return p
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
        measured.removeAll()
        player?.stop()
        player = nil
        pendingFraction = nil
        chunks = []
        chunkRanges = []
        charsBefore = []
        totalChars = 0
        transcript = ""
        source = nil
        resumed = false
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
            }
        case .loading, .idle:
            break
        }
        Test.trace("state \(state)")
        onChange?()
    }

    func step(_ delta: Int) {
        guard hasContent else { return }
        let target = min(max(index + delta, 0), chunks.count - 1)
        // Back on the first chunk, or any step to the same chunk, plays it
        // again from its first word.
        pendingFraction = nil
        jump(to: target)
    }

    func startOver() {
        guard hasContent else { return }
        Test.trace("start over")
        pendingFraction = nil
        jump(to: 0)
    }

    /// Play chunk `chunk` from `fraction` (0 to 1) of its length.
    func seek(chunk: Int, fraction: Double) {
        guard hasContent else { return }
        let target = min(max(chunk, 0), chunks.count - 1)
        // Never land on the very end: the chunk would end at once.
        let f = min(max(fraction, 0), 0.98)
        Test.trace("seek chunk \(target + 1) fraction \(String(format: "%.3f", f))")
        if target == index, let p = player {
            p.currentTime = f * p.duration
            if state == .paused { p.play(); state = .playing }
            onChange?()
            return
        }
        pendingFraction = f > 0.005 ? f : nil
        jump(to: target)
    }

    /// Play from `progress` (0 to 1) of the whole text, counted in characters.
    func seek(progress: Double) {
        guard hasContent, totalChars > 0 else { return }
        let target = min(max(progress, 0), 1) * Double(totalChars)
        var chunk = chunks.count - 1
        for i in chunks.indices where Double(charsBefore[i] + chunkRanges[i].length) > target { chunk = i; break }
        let length = Double(max(chunkRanges[chunk].length, 1))
        seek(chunk: chunk, fraction: (target - Double(charsBefore[chunk])) / length)
    }

    private func jump(to target: Int) {
        player?.stop()
        player = nil
        index = target
        saveResume()
        failed.remove(target)
        state = .loading
        // Requests far from the new position only waste calls.
        for (i, cancel) in inFlight where i < target || i > target + aheadCount {
            cancel()
            inFlight[i] = nil
        }
        trimMemory()
        fill()
        onChange?()
    }

    func setRate(_ rate: Float) {
        Prefs.rate = rate
        player?.rate = rate
        onChange?()
    }

    // MARK: Position, for the slider, the labels and the word highlight

    /// How far the player is into the current chunk, 0 to 1. Nil when no
    /// audio is loaded.
    var playbackFraction: Double? {
        guard let p = player, p.duration > 0 else { return nil }
        return min(max(p.currentTime / p.duration, 0), 1)
    }

    /// Progress through the whole text by characters, 0 to 1.
    var progress: Double {
        guard totalChars > 0, chunkRanges.indices.contains(index) else { return 0 }
        let f = playbackFraction ?? pendingFraction ?? 0
        return min((Double(charsBefore[index]) + f * Double(chunkRanges[index].length)) / Double(totalChars), 1)
    }

    var charsPerSecond: Double {
        measuredSeconds > 5 ? measuredChars / measuredSeconds : Prefs.charsPerSecond
    }

    var remainingSeconds: Double {
        Double(totalChars) * (1 - progress) / (charsPerSecond * Double(Prefs.rate))
    }

    // MARK: Audio: disk, network, play

    /// "Prepare audio on open" off means: fetch only the chunk needed now.
    private var aheadCount: Int { Prefs.prepare ? Config.prefetchAhead : 0 }

    /// Get audio for the current chunk and the next few, then play when the
    /// current chunk is ready.
    private func fill() {
        guard hasContent else { return }
        let last = min(index + aheadCount, chunks.count - 1)
        for i in index...last {
            if audio[i] != nil || inFlight[i] != nil || failed.contains(i) { continue }
            if loadFromDisk(i) { continue }
            if inFlight.count >= Config.maxParallelRequests { break }
            request(i)
        }
        playIfReady()
    }

    private func loadFromDisk(_ i: Int) -> Bool {
        guard Prefs.saveAudio,
              let data = AudioCache.read(AudioCache.key(text: chunks[i], speaker: Prefs.speaker)) else { return false }
        audio[i] = data
        Log.write("chunk \(i + 1) from disk")
        Test.trace("cache hit chunk \(i + 1) bytes \(data.count)")
        return true
    }

    private func request(_ i: Int) {
        let gen = generation
        let text = chunks[i]
        let speaker = Prefs.speaker
        Test.trace("fetch chunk \(i + 1) chars \(chunkRanges[i].length)")
        inFlight[i] = SarvamTTS.synthesize(text, apiKey: apiKey, speaker: speaker) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, gen == self.generation else { return }
                self.inFlight[i] = nil
                switch result {
                case .success(let data):
                    Test.trace("fetched chunk \(i + 1) bytes \(data.count)")
                    self.audio[i] = data
                    if Prefs.saveAudio { AudioCache.write(AudioCache.key(text: text, speaker: speaker), data) }
                    self.trimMemory()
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

    /// Keep audio for a few chunks behind, so Back is instant, and for the
    /// chunks fetched ahead. Drop the rest.
    private func trimMemory() {
        for i in audio.keys where i < index - 3 || i > index + Config.prefetchAhead + 2 { audio[i] = nil }
    }

    private func playIfReady() {
        guard state == .loading, let data = audio[index] else { return }
        guard let p = makePlayer(data) else {
            // Bad audio bytes: drop them, so Play fetches this part again.
            audio[index] = nil
            AudioCache.remove(AudioCache.key(text: chunks[index], speaker: Prefs.speaker))
            state = .paused
            Log.write("chunk \(index + 1) audio did not decode")
            onError?("Could not play the audio for this part. Press Play to try again.")
            onChange?()
            return
        }
        if !measured.contains(index), p.duration > 0.3 {
            measured.insert(index)
            measuredChars += Double(chunkRanges[index].length)
            measuredSeconds += p.duration
            if measuredSeconds > 5 { Prefs.charsPerSecond = min(max(measuredChars / measuredSeconds, 8), 25) }
        }
        p.prepareToPlay()
        if let f = pendingFraction { p.currentTime = f * p.duration }
        pendingFraction = nil
        p.play()
        player = p
        state = .playing
        Test.trace("play \(index + 1)/\(chunks.count) bytes \(data.count) duration \(String(format: "%.2f", p.duration)) from \(String(format: "%.2f", p.currentTime)) cps \(String(format: "%.1f", charsPerSecond))")
        onChange?()
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        guard p === player else { return }
        player = nil
        if index + 1 < chunks.count {
            index += 1
            saveResume()
            state = .loading
            // A chunk that failed while it was fetched ahead gets a new try now.
            failed.remove(index)
            fill()
            onChange?()
        } else {
            Test.trace("finished")
            // The text was heard to the end, so the next read starts at the top.
            Prefs.resumeIndex = 0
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
    /// The second value is the name of the app the text came from.
    static func read(completion: @escaping (String?, String?) -> Void) {
        // A second hotkey press while the first is still at work is dropped.
        guard !busy else { return }
        let front = NSWorkspace.shared.frontmostApplication
        let name = front?.localizedName ?? "?"
        let own = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let source = own ? nil : front?.localizedName
        if let text = viaAccessibility() {
            Log.write("selection from \(name): accessibility, \(text.count) chars")
            return completion(text, source)
        }
        busy = true
        viaCopy(pid: own ? nil : front?.processIdentifier) { text, way in
            busy = false
            Log.write("selection from \(name): \(way), \(text.map { "\($0.count) chars" } ?? "nothing")")
            completion(text, source)
        }
    }
}

// MARK: - Colours

enum Theme {
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }

    static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// The one accent colour of the player.
    static let accent = dynamic(light: hex(0x4B2FA8), dark: hex(0xA996F2))
    /// The glyph on top of the accent colour.
    static let onAccent = dynamic(light: .white, dark: hex(0x1B1240))
}

/// A highlight colour pair: a light tone for the sentence that plays and a
/// stronger tone for the word. Both are see-through, so the normal text
/// colour stays readable on top in light and dark appearance.
struct Palette {
    let name: String
    let base: NSColor
    let sentence: NSColor
    let word: NSColor

    init(_ name: String, _ rgb: UInt32) {
        self.name = name
        let c = Theme.hex(rgb)
        base = c
        sentence = Theme.dynamic(light: c.withAlphaComponent(0.20), dark: c.withAlphaComponent(0.28))
        word = Theme.dynamic(light: c.withAlphaComponent(0.50), dark: c.withAlphaComponent(0.58))
    }

    static let all = [
        Palette("Purple", 0x7C5CE0), Palette("Blue", 0x3B82F6), Palette("Green", 0x22A565),
        Palette("Yellow", 0xE3B000), Palette("Orange", 0xF08A24), Palette("Pink", 0xE8589A),
    ]
    static var current: Palette { all[min(max(Prefs.palette, 0), all.count - 1)] }
}

// MARK: - The floating player panel

/// A borderless panel that never takes keyboard focus, so the app with the
/// selected text stays active.
final class PlayerPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// The panel is never the key window. A control in a window that is not key
// drops the first click unless it says it wants it, so each control used in
// the panel says so.
final class PanelPopUp: NSPopUpButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// macOS draws its own switch and slider grey in a window that is not key,
// so "on" and "off" look the same. These two small controls draw themselves
// and keep the accent colour.

final class PanelSwitch: NSControl {
    var isOn = false { didSet { needsDisplay = true } }

    convenience init(label: String, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 18).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(label)
    }

    override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { toggle(); return true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private func toggle() {
        guard isEnabled else { return }
        isOn.toggle()
        sendAction(action, to: target)
    }

    // The switch changes on mouse down, so it answers at once.
    override func mouseDown(with event: NSEvent) { toggle() }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        (isOn ? Theme.accent : NSColor.labelColor.withAlphaComponent(0.22)).withAlphaComponent(isOn ? alpha : 0.22 * alpha).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let d = bounds.height - 4
        let knob = NSRect(x: isOn ? bounds.maxX - d - 2 : 2, y: 2, width: d, height: d)
        NSColor.white.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }
}

final class PanelSlider: NSControl {
    /// 0 to 1.
    var value: Double = 0 { didSet { if abs(value - oldValue) > 0.0005 { needsDisplay = true } } }
    /// True while the mouse holds the knob.
    private(set) var isHeld = false
    /// Called for each step of a drag, then once when the mouse lets go.
    var onDrag: ((Double) -> Void)?
    var onRelease: ((Double) -> Void)?

    convenience init(label: String) {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 16).isActive = true
        toolTip = label
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(label)
    }

    override func accessibilityValue() -> Any? { "\(Int(value * 100)) percent" }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private let knob: CGFloat = 12

    private func value(at event: NSEvent) -> Double {
        let x = convert(event.locationInWindow, from: nil).x
        return Double(min(max((x - knob / 2) / max(bounds.width - knob, 1), 0), 1))
    }

    override func mouseDown(with event: NSEvent) {
        isHeld = true
        value = value(at: event)
        onDrag?(value)
        display()
        while let e = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            value = value(at: e)
            if e.type == .leftMouseUp { break }
            onDrag?(value)
            display()
        }
        isHeld = false
        onRelease?(value)
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: knob / 2, y: bounds.midY - 2, width: bounds.width - knob, height: 4)
        NSColor.labelColor.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        let x = track.minX + track.width * CGFloat(value)
        Theme.accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: x - track.minX, height: 4), xRadius: 2, yRadius: 2).fill()
        let d = isHeld ? knob + 2 : knob
        NSBezierPath(ovalIn: NSRect(x: x - d / 2, y: bounds.midY - d / 2, width: d, height: d)).fill()
    }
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Press feedback: the button dims for as long as the mouse is down.
    override func mouseDown(with event: NSEvent) {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        super.mouseDown(with: event)
        layer?.backgroundColor = nil
    }
}

/// A button with a filled, rounded background: the round play button and the
/// wide "Start over" button.
final class FilledButton: NSButton {
    private var fill: NSColor = .clear

    convenience init(title: String = "", tip: String, fill: NSColor, tint: NSColor, radius: CGFloat,
                     target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        self.target = target
        self.action = action
        self.fill = fill
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        font = .systemFont(ofSize: 13, weight: .medium)
        toolTip = tip
        setAccessibilityLabel(title.isEmpty ? tip : title)
        contentTintColor = tint
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = radius
        applyFill()
    }

    func setSymbol(_ name: String, size: CGFloat) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        image = NSImage(systemSymbolName: name, accessibilityDescription: toolTip)?.withSymbolConfiguration(cfg)
    }

    // A layer colour is fixed when it is set, so set it again when the Mac
    // changes between light and dark.
    private func applyFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = fill.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Press feedback: the button dims for as long as the mouse is down.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        alphaValue = 0.7
        super.mouseDown(with: event)
        alphaValue = 1
    }
}

/// One round colour choice. The left half shows the light tone and the right
/// half the strong tone.
final class SwatchButton: NSButton {
    private var palette = Palette.all[0]
    var chosen = false { didSet { needsDisplay = true } }
    private var pressed = false

    convenience init(palette: Palette, index: Int, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        self.palette = palette
        self.target = target
        self.action = action
        tag = index
        title = ""
        isBordered = false
        toolTip = palette.name
        setAccessibilityLabel("\(palette.name) highlight")
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 30).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 5, dy: 5))
        NSGraphicsContext.saveGraphicsState()
        circle.addClip()
        palette.base.withAlphaComponent(0.38).setFill()
        bounds.fill()
        palette.base.setFill()
        NSRect(x: bounds.midX, y: 0, width: bounds.width / 2, height: bounds.height).fill()
        if pressed {
            NSColor.black.withAlphaComponent(0.2).setFill()
            bounds.fill(using: .sourceOver)
        }
        NSGraphicsContext.restoreGraphicsState()
        if chosen {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            ring.lineWidth = 1.5
            Theme.accent.setStroke()
            ring.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        display()
        super.mouseDown(with: event)
        pressed = false
        needsDisplay = true
    }
}

/// A small label on a tone of the chosen colour.
final class Chip: NSView {
    var fill: NSColor = .clear { didSet { needsDisplay = true } }
    private let label = NSTextField(labelWithString: "")

    convenience init(_ text: String) {
        self.init(frame: .zero)
        label.stringValue = text
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
}

/// The text of the read. A click on a word reports the character under it.
final class TranscriptView: NSTextView {
    var onClick: ((Int) -> Void)?
    private var downPoint: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // A drag on the text must not move the panel.
    override var mouseDownCanMoveWindow: Bool { false }

    // The text is not selectable. A press and a release at one place is a
    // click on a word.
    override func mouseDown(with event: NSEvent) { downPoint = event.locationInWindow }

    override func mouseUp(with event: NSEvent) {
        defer { downPoint = nil }
        guard let down = downPoint else { return }
        let up = event.locationInWindow
        guard abs(up.x - down.x) < 4, abs(up.y - down.y) < 4, let i = characterIndex(at: up) else { return }
        onClick?(i)
    }

    private func characterIndex(at windowPoint: NSPoint) -> Int? {
        guard let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 else { return nil }
        var p = convert(windowPoint, from: nil)
        p.x -= textContainerOrigin.x
        p.y -= textContainerOrigin.y
        let glyph = lm.glyphIndex(for: p, in: tc)
        // A click on empty space after the last line is not a click on a word.
        let rect = lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc)
        guard rect.insetBy(dx: -6, dy: -3).contains(p) else { return nil }
        return lm.characterIndexForGlyph(at: glyph)
    }

    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .pointingHand) }
}

final class TranscriptScroll: NSScrollView {
    var onUserScroll: (() -> Void)?
    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
    }
}

final class PlayerController {
    private static let width: CGFloat = 380
    private static let inner: CGFloat = 348

    private let reader: Reader
    private let panel: PlayerPanel
    private let titleLabel = NSTextField(labelWithString: "Boyle")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let scroll = TranscriptScroll()
    private var textView: TranscriptView!
    private let slider = PanelSlider(label: "Position in the text")
    private let percentLabel = NSTextField(labelWithString: "0%")
    private let leftLabel = NSTextField(labelWithString: "")
    private var labelsRow: NSView!
    private var controlsRow: NSView!
    private var settingsBox: NSStackView!
    private var playButton: FilledButton!
    private var rateButton: NSButton!
    private var settingsButton: IconButton!
    private let voicePopUp = PanelPopUp(frame: .zero, pullsDown: false)
    private var switches: [(key: String, control: PanelSwitch)] = []
    private var swatches: [SwatchButton] = []
    private let sentenceChip = Chip("Sentence")
    private let wordChip = Chip("Current word")
    private let spinner = NSProgressIndicator()
    private var hideMessageWork: DispatchWorkItem?
    private var placed = false
    private var settingsOpen = Test.args.contains("--settings-open")

    // What the transcript shows now. The highlight changes only when one of
    // these changes, so a tick that finds the same word costs almost nothing.
    private var shownRead = -1
    private var shownChunk = -1
    private var shownWord = -1
    private var shownPalette = -1
    private var words: [NSRange] = []
    private var tick: Timer?
    /// The user scrolled the text by hand. Follow waits for the next sentence.
    private var followPaused = false
    /// Where a scroll glide is going, while it runs.
    private var glideTarget: CGFloat?

    init(reader: Reader) {
        self.reader = reader
        panel = PlayerPanel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 220),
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

    // MARK: Build

    private func smallLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11, weight: .medium)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func spacer() -> NSView {
        let v = NSView()
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return v
    }

    private func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let r = NSStackView(views: views)
        r.spacing = spacing
        r.alignment = .centerY
        return r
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

        // Header: icon, where the text came from, close.
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        icon.contentTintColor = Theme.accent
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let close = IconButton(symbol: "xmark", tip: "Stop and close", size: 11, target: self, action: #selector(closeTapped))
        close.contentTintColor = .secondaryLabelColor
        let header = row([icon, titleLabel, spacer(), close])

        buildTranscript()

        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.textColor = .systemOrange
        messageLabel.maximumNumberOfLines = 3
        messageLabel.preferredMaxLayoutWidth = Self.inner
        messageLabel.isHidden = true

        // The label follows the drag. The seek waits for the mouse to let
        // go: a seek on every drag step would start and cancel a network
        // call each time.
        slider.onDrag = { [weak self] value in self?.percentLabel.stringValue = "\(Int(value * 100))%" }
        slider.onRelease = { [weak self] value in
            self?.followPaused = false
            self?.reader.seek(progress: value)
        }

        for l in [percentLabel, leftLabel] {
            l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            l.textColor = .secondaryLabelColor
        }
        labelsRow = row([percentLabel, spacer(), leftLabel])

        buildControls()
        buildSettings()

        let column = NSStackView(views: [header, scroll, messageLabel, slider, labelsRow, controlsRow, settingsBox])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.setCustomSpacing(2, after: slider)
        column.setCustomSpacing(4, after: labelsRow)
        column.setCustomSpacing(10, after: controlsRow)
        column.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 12, right: 16)
        column.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(column)
        var constraints = [
            column.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            column.topAnchor.constraint(equalTo: blur.topAnchor),
            column.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            blur.widthAnchor.constraint(equalToConstant: Self.width),
            scroll.heightAnchor.constraint(equalToConstant: 112),
        ]
        for v in column.arrangedSubviews {
            constraints.append(v.widthAnchor.constraint(equalToConstant: Self.inner))
        }
        NSLayoutConstraint.activate(constraints)
    }

    private func buildTranscript() {
        // TextKit 1 on purpose: the highlight uses the layout manager's
        // temporary attributes, which change colour without a text edit.
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: Self.inner, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        textView = TranscriptView(frame: NSRect(x: 0, y: 0, width: Self.inner, height: 112), textContainer: container)
        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 0, height: 3)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 112)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Text that Boyle reads")
        textView.toolTip = "Click a word to play from there"
        textView.onClick = { [weak self] i in self?.wordClicked(at: i) }

        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.onUserScroll = { [weak self] in self?.followPaused = true }
    }

    private func buildControls() {
        rateButton = NSButton(title: "", target: self, action: #selector(rateTapped))
        rateButton.isBordered = false
        rateButton.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        rateButton.contentTintColor = .secondaryLabelColor
        rateButton.toolTip = "Change speed"
        rateButton.setAccessibilityLabel("Change speed")
        rateButton.alignment = .left

        let back = IconButton(symbol: "backward.end.fill", tip: "Back one sentence", size: 13, target: self, action: #selector(backTapped))
        let forward = IconButton(symbol: "forward.end.fill", tip: "Forward one sentence", size: 13, target: self, action: #selector(forwardTapped))
        playButton = FilledButton(tip: "Pause", fill: Theme.accent, tint: Theme.onAccent, radius: 20,
                                  target: self, action: #selector(playTapped))
        playButton.setSymbol("pause.fill", size: 15)
        settingsButton = IconButton(symbol: "slider.horizontal.3", tip: "Show settings", size: 13, target: self, action: #selector(settingsTapped))

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        let center = row([back, playButton, forward], spacing: 14)
        let bar = NSView()
        for v in [rateButton!, spinner, center, settingsButton!] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(v)
        }
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 42),
            playButton.widthAnchor.constraint(equalToConstant: 40),
            playButton.heightAnchor.constraint(equalToConstant: 40),
            rateButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            rateButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            rateButton.widthAnchor.constraint(equalToConstant: 46),
            spinner.leadingAnchor.constraint(equalTo: rateButton.trailingAnchor, constant: 6),
            spinner.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            // The play button sits in the middle of the panel, whatever the
            // widths of the items at the two ends.
            center.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            center.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            settingsButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 6),
            settingsButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        controlsRow = bar
    }

    private func buildSettings() {
        let line = NSBox()
        line.boxType = .separator

        for s in Config.speakers { voicePopUp.addItem(withTitle: s.name) }
        voicePopUp.target = self
        voicePopUp.action = #selector(voicePicked)
        voicePopUp.setAccessibilityLabel("Reading voice")

        func switchRow(_ title: String, _ key: String) -> NSView {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            let sw = PanelSwitch(label: title, target: self, action: #selector(switchChanged(_:)))
            switches.append((key, sw))
            return row([label, spacer(), sw])
        }
        let rows = [
            switchRow("Follow as I listen", "follow"),
            switchRow("Keep reading line centered", "centered"),
            switchRow("Prepare audio on open", "prepare"),
            switchRow("Save audio for faster resume", "saveAudio"),
        ]

        let reset = NSButton(title: "Reset", target: self, action: #selector(resetColors))
        reset.isBordered = false
        reset.font = .systemFont(ofSize: 11, weight: .medium)
        reset.contentTintColor = Theme.accent
        reset.toolTip = "Go back to purple"
        let colorsHeader = row([smallLabel("Highlight colors"), spacer(), reset])

        swatches = Palette.all.enumerated().map {
            SwatchButton(palette: $0.element, index: $0.offset, target: self, action: #selector(swatchTapped(_:)))
        }
        let swatchRow = row(swatches + [spacer()], spacing: 6)
        let chips = row([sentenceChip, wordChip, spacer()])

        let startOver = FilledButton(title: "Start over", tip: "Play from the first sentence",
                                     fill: NSColor.labelColor.withAlphaComponent(0.08), tint: .labelColor, radius: 8,
                                     target: self, action: #selector(startOverTapped))
        startOver.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let hint = NSTextField(labelWithString: "Click a word in the text to play from there.")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let views: [NSView] = [line, smallLabel("Reading voice"), voicePopUp] + rows
            + [colorsHeader, swatchRow, chips, startOver, hint]
        settingsBox = NSStackView(views: views)
        settingsBox.orientation = .vertical
        settingsBox.alignment = .leading
        settingsBox.spacing = 8
        settingsBox.setCustomSpacing(12, after: line)
        settingsBox.setCustomSpacing(4, after: settingsBox.arrangedSubviews[1])
        settingsBox.setCustomSpacing(12, after: voicePopUp)
        settingsBox.setCustomSpacing(14, after: rows[3])
        settingsBox.setCustomSpacing(2, after: colorsHeader)
        settingsBox.setCustomSpacing(14, after: chips)
        settingsBox.setCustomSpacing(6, after: startOver)
        for v in views where !(v === swatchRow) {
            v.widthAnchor.constraint(equalTo: settingsBox.widthAnchor).isActive = true
        }
        // The swatches have a 5 pt clear edge. Pull the row left so the
        // colour circles line up with the labels.
        swatchRow.edgeInsets = NSEdgeInsets(top: 0, left: -5, bottom: 0, right: 0)
        swatchRow.widthAnchor.constraint(equalTo: settingsBox.widthAnchor).isActive = true
    }

    // MARK: Actions

    @objc private func backTapped() { reader.step(-1) }
    @objc private func forwardTapped() { reader.step(1) }
    @objc private func playTapped() { reader.togglePause() }
    @objc private func closeTapped() { reader.stop() }
    @objc private func startOverTapped() { reader.startOver() }
    @objc private func rateTapped() {
        let rates = Config.rates
        let i = rates.firstIndex(where: { abs($0 - Prefs.rate) < 0.01 }) ?? 1
        reader.setRate(rates[(i + 1) % rates.count])
    }

    @objc private func settingsTapped() { toggleSettings() }

    func toggleSettings() {
        settingsOpen.toggle()
        Test.trace("settings \(settingsOpen ? "open" : "closed")")
        refresh()
    }

    @objc private func voicePicked() {
        let i = voicePopUp.indexOfSelectedItem
        guard Config.speakers.indices.contains(i), Config.speakers[i].id != Prefs.speaker else { return }
        Prefs.speaker = Config.speakers[i].id
        reader.speakerChanged()
    }

    @objc private func switchChanged(_ sender: PanelSwitch) {
        guard let key = switches.first(where: { $0.control === sender })?.key else { return }
        setOption(key, sender.isOn)
    }

    func setOption(_ key: String, _ on: Bool) {
        switch key {
        case "follow": Prefs.follow = on
        case "centered": Prefs.centered = on
        case "prepare": Prefs.prepare = on
        default: Prefs.saveAudio = on
        }
        Test.trace("option \(key) \(on ? "on" : "off")")
        followPaused = false
        refresh()
        followScroll(sentenceChanged: true)
    }

    @objc private func swatchTapped(_ sender: SwatchButton) { setPalette(sender.tag) }
    @objc private func resetColors() { setPalette(0) }

    func setPalette(_ i: Int) {
        Prefs.palette = i
        Test.trace("palette \(Palette.current.name)")
        refresh()
    }

    private func wordClicked(at character: Int) {
        guard let chunk = reader.chunkRanges.firstIndex(where: { NSLocationInRange(character, $0) }) else { return }
        let range = reader.chunkRanges[chunk]
        let local = character - range.location
        let list = Self.wordRanges(in: reader.chunks[chunk])
        guard let word = list.last(where: { $0.location <= local }) ?? list.first else { return }
        Test.trace("click character \(character) is chunk \(chunk + 1) word \((list.firstIndex(of: word) ?? 0) + 1)/\(list.count)")
        followPaused = false
        // Half a character past the word start, so rounding cannot land on
        // the word before.
        reader.seek(chunk: chunk, fraction: (Double(word.location) + 0.5) / Double(max(range.length, 1)))
    }

    // MARK: Transcript and highlight

    static func wordRanges(in text: String) -> [NSRange] {
        var out: [NSRange] = []
        let ns = text as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byWords, .substringNotRequired]) { _, r, _, _ in
            out.append(r)
        }
        return out
    }

    private func loadTranscript() {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        textView.textStorage?.setAttributedString(NSAttributedString(string: reader.transcript, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ]))
        if let tc = textView.textContainer { textView.layoutManager?.ensureLayout(for: tc) }
        textView.sizeToFit()
        shownRead = reader.readID
        shownChunk = -1
        followPaused = false
        scroll.contentView.setBoundsOrigin(.zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Paint the sentence tone on the chunk that plays.
    private func showChunk() {
        guard let lm = textView.layoutManager, reader.chunkRanges.indices.contains(reader.index) else { return }
        let sentenceChanged = shownChunk != reader.index
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: textView.textStorage?.length ?? 0))
        lm.addTemporaryAttribute(.backgroundColor, value: Palette.current.sentence, forCharacterRange: reader.chunkRanges[reader.index])
        words = Self.wordRanges(in: reader.currentText)
        shownChunk = reader.index
        shownPalette = Prefs.palette
        shownWord = -1
        if sentenceChanged {
            // A new sentence takes the view back from a hand scroll.
            followPaused = false
            followScroll(sentenceChanged: true)
        }
    }

    /// Bulbul gives no word times. The word is a guess: the player is at some
    /// fraction of the audio, so the voice is near the same fraction of the
    /// characters.
    private func updateWord() {
        guard shownChunk == reader.index, !words.isEmpty, let lm = textView.layoutManager,
              let fraction = reader.playbackFraction else { return }
        let chunk = reader.chunkRanges[shownChunk]
        let position = Int(fraction * Double(chunk.length))
        var w = 0
        for (i, r) in words.enumerated() {
            if r.location > position { break }
            w = i
        }
        guard w != shownWord else { return }
        func absolute(_ i: Int) -> NSRange { NSRange(location: chunk.location + words[i].location, length: words[i].length) }
        if words.indices.contains(shownWord) {
            lm.addTemporaryAttribute(.backgroundColor, value: Palette.current.sentence, forCharacterRange: absolute(shownWord))
        }
        lm.addTemporaryAttribute(.backgroundColor, value: Palette.current.word, forCharacterRange: absolute(w))
        shownWord = w
        Test.trace("word chunk \(shownChunk + 1) word \(w + 1)/\(words.count) at \(String(format: "%.2f", fraction))")
        followScroll(sentenceChanged: false)
    }

    /// Keep the sentence that plays in view.
    private func followScroll(sentenceChanged: Bool) {
        guard Prefs.follow, !followPaused, reader.chunkRanges.indices.contains(shownChunk),
              let lm = textView.layoutManager, let tc = textView.textContainer else { return }
        let chunk = reader.chunkRanges[shownChunk]
        let wordStart = chunk.location + (words.indices.contains(shownWord) ? words[shownWord].location : 0)
        let top = textView.textContainerOrigin.y
        let line = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: wordStart), effectiveRange: nil)
            .offsetBy(dx: 0, dy: top)
        let sentence = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: chunk, actualCharacterRange: nil), in: tc)
            .offsetBy(dx: 0, dy: top)
        let visible = scroll.contentView.bounds

        var target: CGFloat?
        if Prefs.centered {
            target = line.midY - visible.height / 2
        } else if sentenceChanged, sentence.minY < visible.minY || sentence.maxY > visible.maxY {
            target = sentence.minY - 3
        } else if line.minY < visible.minY || line.maxY > visible.maxY {
            // A sentence taller than the view: move with the line.
            target = line.minY - 3
        }
        guard let wanted = target else { return }
        let y = min(max(wanted, 0), max(0, textView.frame.height - visible.height))
        guard abs(y - visible.minY) > 0.5, y != glideTarget else { return }
        Test.trace("scroll to \(Int(y)) of \(Int(textView.frame.height)) \(Prefs.centered ? "centered" : "into view")")
        let clip = scroll.contentView
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            clip.setBoundsOrigin(NSPoint(x: 0, y: y))
        } else {
            // A short glide, so the eye can follow the text to its new place.
            glideTarget = y
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: y))
            }, completionHandler: { [weak self] in
                if self?.glideTarget == y { self?.glideTarget = nil }
            })
        }
        scroll.reflectScrolledClipView(clip)
    }

    private func updateProgress() {
        let progress = reader.progress
        // The mouse holds the slider: do not pull it away.
        if !slider.isHeld {
            slider.value = progress
            let percent = "\(Int(progress * 100))%"
            if percentLabel.stringValue != percent { percentLabel.stringValue = percent }
        }
        let left = Self.leftTitle(seconds: reader.remainingSeconds)
        if leftLabel.stringValue != left { leftLabel.stringValue = left }
        let line = "progress \(Int(progress * 100))% \(left)"
        if line != lastProgressLine { lastProgressLine = line; Test.trace(line) }
    }
    private var lastProgressLine = ""

    static func leftTitle(seconds: Double) -> String {
        seconds < 60 ? "Less than a minute left" : "About \(Int((seconds / 60).rounded())) min left"
    }

    /// While audio plays, move the word highlight and the slider 16 times a
    /// second. The timer stops with the audio, so an idle panel costs nothing.
    private func setTicking(_ on: Bool) {
        if on, tick == nil {
            tick = Timer.scheduledTimer(withTimeInterval: 1.0 / 16, repeats: true) { [weak self] _ in
                self?.updateWord()
                self?.updateProgress()
            }
        } else if !on, tick != nil {
            tick?.invalidate()
            tick = nil
        }
    }

    // MARK: Show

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
            setTicking(false)
            panel.orderOut(nil)
            return
        }

        titleLabel.stringValue = reader.source.map { "From \($0)" } ?? "Boyle"
        for v in [scroll, slider, labelsRow!, controlsRow!] as [NSView] { v.isHidden = !active }
        settingsBox.isHidden = !(active && settingsOpen)
        settingsButton.contentTintColor = settingsOpen ? Theme.accent : .labelColor
        settingsButton.toolTip = settingsOpen ? "Hide settings" : "Show settings"
        settingsButton.setAccessibilityLabel(settingsButton.toolTip)

        rateButton.title = Self.rateTitle(Prefs.rate)
        if let i = Config.speakers.firstIndex(where: { $0.id == Prefs.speaker }) { voicePopUp.selectItem(at: i) }
        for s in switches {
            let on: Bool
            switch s.key {
            case "follow": on = Prefs.follow
            case "centered": on = Prefs.centered
            case "prepare": on = Prefs.prepare
            default: on = Prefs.saveAudio
            }
            s.control.isOn = on
        }
        // "Centered" has no effect while follow is off.
        if let c = switches.first(where: { $0.key == "centered" })?.control, c.isEnabled != Prefs.follow {
            c.isEnabled = Prefs.follow
            c.needsDisplay = true
        }
        for s in swatches { s.chosen = s.tag == Prefs.palette }
        sentenceChip.fill = Palette.current.sentence
        wordChip.fill = Palette.current.word

        switch reader.state {
        case .playing:
            playButton.setSymbol("pause.fill", size: 15)
            playButton.toolTip = "Pause"
            spinner.stopAnimation(nil)
        case .paused:
            playButton.setSymbol("play.fill", size: 15)
            playButton.toolTip = "Play"
            spinner.stopAnimation(nil)
        case .loading:
            playButton.setSymbol("pause.fill", size: 15)
            playButton.toolTip = "Pause"
            spinner.startAnimation(nil)
        case .idle:
            spinner.stopAnimation(nil)
        }
        playButton.setAccessibilityLabel(playButton.toolTip)

        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: Self.width, height: 220)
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

        // The text needs its final width before a highlight or a scroll.
        if active {
            if shownRead != reader.readID { loadTranscript() }
            if shownChunk != reader.index || shownPalette != Prefs.palette { showChunk() }
            updateWord()
            updateProgress()
        }
        setTicking(active && reader.state == .playing)

        // No open animation: the hotkey opens this panel many times a day.
        panel.orderFrontRegardless()
    }

    static func rateTitle(_ rate: Float) -> String {
        let s = String(format: "%.2f", rate).replacingOccurrences(of: "0+$", with: "", options: .regularExpression)
        return (s.hasSuffix(".") ? String(s.dropLast()) : s) + "×"
    }

    // MARK: Test hooks (used only with --say and --script)

    /// The panel's place on the screen, as screencapture -R wants it.
    func testFrame() -> String {
        let f = panel.frame
        let h = NSScreen.screens.first?.frame.height ?? 0
        return "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),\(Int(f.height))"
    }

    /// Send a real mouse down and up to the panel at a character of the text.
    func testClick(character: Int) {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return }
        textView.scrollRangeToVisible(NSRange(location: character, length: 1))
        var r = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: NSRange(location: character, length: 1), actualCharacterRange: nil), in: tc)
        r = r.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        let point = textView.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                panel.sendEvent(e)
            }
        }
    }

    /// Act as a hand scroll: move the text and pause follow.
    func testUserScroll(to y: CGFloat) {
        followPaused = true
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        Test.trace("user scroll to \(Int(y))")
    }

    func testState() -> String {
        "visible top \(Int(scroll.contentView.bounds.minY)) chunk \(shownChunk + 1) word \(shownWord + 1) followPaused \(followPaused) panel \(Int(panel.frame.width))x\(Int(panel.frame.height))"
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

        // A test copy must not take the hotkeys of the copy the user runs.
        if !Test.active { registerHotKeys() }
        AudioCache.prune()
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

        // `Boyle --say "text"` or `--say-file path` starts a read at launch.
        // Used to test the audio path without a selection.
        if Test.active {
            runTestRead()
            return
        }

        if !Selection.isTrusted { Selection.promptForAccess() }
        if KeyStore.read() == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.askForKey() }
        }
    }

    /// Start a read and say so when it starts at a saved place.
    private func begin(_ text: String, key: String, source: String?) -> Bool {
        guard reader.start(text: text, apiKey: key, source: source) else { return false }
        if reader.resumed {
            player.showMessage("Reading on from where you stopped.", seconds: 4)
        }
        return true
    }

    // MARK: Test run

    /// `--script "0:prepare=0;3:seek=0.5;9:quit"` runs each command at its
    /// second. Commands at second 0 run before the read starts. Add
    /// `--keep-prefs` to keep the test settings of the run before.
    private func runTestRead() {
        if !Test.args.contains("--keep-prefs") { Prefs.resetForTest() }
        var steps: [(at: Double, command: String)] = []
        for part in (Test.value("--script") ?? "").split(separator: ";") {
            let pair = part.split(separator: ":", maxSplits: 1)
            if pair.count == 2, let t = Double(pair[0]) { steps.append((t, String(pair[1]))) }
        }
        for s in steps where s.at == 0 { runTest(s.command) }
        var text = Test.value("--say") ?? ""
        if let path = Test.value("--say-file") { text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
        guard let key = KeyStore.read() else { print("no key"); exit(1) }
        if !begin(text, key: key, source: Test.value("--source")) { print("no words"); exit(1) }
        for s in steps where s.at > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + s.at) { self.runTest(s.command) }
        }
    }

    private func runTest(_ command: String) {
        let pair = command.split(separator: "=", maxSplits: 1).map(String.init)
        let arg = pair.count > 1 ? pair[1] : ""
        Test.trace("> \(command)")
        switch pair[0] {
        case "follow", "centered", "prepare", "saveAudio": player.setOption(pair[0], arg == "1")
        case "palette": player.setPalette(Int(arg) ?? 0)
        case "settings": player.toggleSettings()
        case "seek": reader.seek(progress: Double(arg) ?? 0)
        case "startover": reader.startOver()
        case "click": player.testClick(character: Int(arg) ?? 0)
        case "scroll": player.testUserScroll(to: CGFloat(Double(arg) ?? 0))
        case "next": reader.step(1)
        case "prev": reader.step(-1)
        case "pause": reader.togglePause()
        case "rate": reader.setRate(Float(arg) ?? 1)
        case "voice": Prefs.speaker = arg; reader.speakerChanged()
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "state": Test.trace("state \(reader.state) index \(reader.index + 1) \(player.testState())")
        case "frame": Test.trace("frame \(player.testFrame())")
        case "stop": reader.stop()
        case "message": player.showMessage(arg, seconds: 3)
        case "quit": exit(0)
        default: Test.trace("unknown command")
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
        Selection.read { [weak self] text, source in
            guard let self = self else { return }
            guard let text = text else {
                let secure = IsSecureEventInputEnabled()
                self.player.showMessage(secure
                    ? "A password field blocks Boyle now. Copy the text with Command+C, then press Control+Option+C."
                    : "No selected text found. Select text and press Control+Option+R. If that fails, copy it and press Control+Option+C.",
                    seconds: 6)
                return
            }
            if !self.begin(text, key: key, source: source) {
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
        if !begin(text, key: key, source: "clipboard") {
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
        if !begin(text, key: key, source: nil) {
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
if !Test.active,
   NSRunningApplication.runningApplications(withBundleIdentifier: "local.boyle")
    .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
