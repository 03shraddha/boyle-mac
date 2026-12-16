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
        s = s.replacingOccurrences(of: ":[a-z0-9_+\\-]+:", with: " ", options: .regularExpression)
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !($0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D)
        }))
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

    /// Bulbul needs a language code. Text that is mostly Devanagari is Hindi;
    /// everything else goes as Indian English, which the default voice reads
    /// together with Hindi words.
    static func languageCode(for s: String) -> String {
        var letters = 0, devanagari = 0
        for u in s.unicodeScalars where CharacterSet.letters.contains(u) {
            letters += 1
            if (0x0900...0x097F).contains(u.value) { devanagari += 1 }
        }
        return letters > 0 && devanagari * 2 > letters ? "hi-IN" : "en-IN"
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
        return URLSession(configuration: c)
    }()

    /// One attempt plus one retry for a network fault or a 5xx answer.
    static func synthesize(_ text: String, apiKey: String, speaker: String,
                           completion: @escaping (Result<Data, TTSError>) -> Void) -> () -> Void {
        final class Box { var cancelled = false; var task: URLSessionDataTask? }
        let box = Box()

        func attempt(_ n: Int) {
            var req = URLRequest(url: Config.endpoint)
            req.httpMethod = "POST"
            req.setValue(apiKey, forHTTPHeaderField: "api-subscription-key")
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            let body: [String: Any] = [
                "text": text,
                "language_code": TextChunker.languageCode(for: text),
                "model": Config.model,
                "speaker": speaker,
                "pace": 1.0,
                "temperature": 0.6,
                "speech_sample_rate": 24000,
                "output_audio_codec": "mp3",
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            box.task = session.dataTask(with: req) { data, response, error in
                if box.cancelled { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let retryable = error != nil || status >= 500 || status == 429
                if retryable && n == 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { if !box.cancelled { attempt(1) } }
                    return
                }
                if let error = error {
                    return completion(.failure(TTSError(message: "Cannot reach Sarvam: \(error.localizedDescription)")))
                }
                if status == 401 || status == 403 {
                    return completion(.failure(TTSError(message: "Sarvam did not accept the API key. Set it again from the menu.")))
                }
                if status == 429 {
                    return completion(.failure(TTSError(message: "Sarvam rate limit reached. Wait a moment, then press Play.")))
                }
                guard status == 200, let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let audios = json["audios"] as? [String], let first = audios.first,
                      let audio = Data(base64Encoded: first), !audio.isEmpty else {
                    let detail = data.flatMap { String(data: $0.prefix(200), encoding: .utf8) } ?? ""
                    return completion(.failure(TTSError(message: "Sarvam returned HTTP \(status). \(detail)")))
                }
                completion(.success(audio))
            }
            box.task?.resume()
        }

        attempt(0)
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
        fill()
        onChange?()
        return true
    }

    func stop() {
        reset()
        onChange?()
    }

    private func reset() {
        generation += 1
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
            state = .paused
            onError?("Could not play the audio for this part.")
        }
        onChange?()
    }

    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        guard p === player else { return }
        player = nil
        if index + 1 < chunks.count {
            index += 1
            state = .loading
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

    /// Ask the focused element for its selected text. Native Mac apps answer.
    private static func viaAccessibility() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element as! AXUIElement, kAXSelectedTextAttribute as CFString, &value) == .success,
              let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Slack, Claude and other Electron apps do not answer the question
    /// above. Press Cmd+C for the user, read the clipboard, then put the old
    /// clipboard content back.
    private static func viaCopy(completion: @escaping (String?) -> Void) {
        let pb = NSPasteboard.general
        let saved: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var copy: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let d = item.data(forType: type) { copy[type] = d } }
            return copy
        }
        let before = pb.changeCount

        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        var tries = 0
        func poll() {
            tries += 1
            if pb.changeCount != before {
                let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
                pb.clearContents()
                if !saved.isEmpty {
                    pb.writeObjects(saved.map { types in
                        let item = NSPasteboardItem()
                        for (type, data) in types { item.setData(data, forType: type) }
                        return item
                    })
                }
                completion((text?.isEmpty ?? true) ? nil : text)
            } else if tries < 16 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: poll)
            } else {
                completion(nil)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
    }

    /// The hotkey is Control+Option+R. Those keys are still down when the
    /// handler runs, and a Cmd+C sent then arrives as Ctrl+Opt+Cmd+C, which
    /// copies nothing. Wait for the keys to come up first.
    private static func whenModifiersReleased(_ work: @escaping () -> Void) {
        var tries = 0
        func check() {
            tries += 1
            let held = CGEventSource.flagsState(.combinedSessionState)
                .intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand])
            if held.isEmpty || tries > 40 { work() }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.025, execute: check) }
        }
        check()
    }

    static func read(completion: @escaping (String?) -> Void) {
        if let text = viaAccessibility() { return completion(text) }
        whenModifiersReleased { viaCopy(completion: completion) }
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
        _ = add(KeyStore.read() == nil ? "Set Sarvam API Key…" : "Change Sarvam API Key…", #selector(askForKey))
        let login = add("Start at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        _ = add("Quit Boyle", #selector(quit), key: "q", mods: [.command])
    }

    // MARK: Actions

    @objc func readSelection() {
        guard Selection.isTrusted else {
            player.showMessage("Boyle needs Accessibility access to read your selection. Turn it on in System Settings, then try again.")
            Selection.promptForAccess()
            return
        }
        guard let key = KeyStore.read() else { return askForKey() }
        Selection.read { [weak self] text in
            guard let self = self else { return }
            guard let text = text, self.reader.start(text: text, apiKey: key) else {
                self.player.showMessage("Select some text first, then press Control+Option+R.", seconds: 4)
                return
            }
        }
    }

    @objc func togglePause() { reader.togglePause() }
    @objc func stopReading() { reader.stop() }

    @objc func pickSpeaker(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { Prefs.speaker = id }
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
                if id.id == 1 { app.readSelection() } else { app.togglePause() }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)

        let signature: OSType = 0x424F594C // "BOYL"
        for (id, key) in [(UInt32(1), kVK_ANSI_R), (UInt32(2), kVK_ANSI_P)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey),
                                EventHotKeyID(signature: signature, id: id),
                                GetApplicationEventTarget(), 0, &ref)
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

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
