import SwiftUI
import Speech
import AVFoundation
import Translation
import CallKit

// MARK: - Model

struct Utterance: Identifiable {
    let id = UUID()
    let original: String
    var translated: String?
    /// true = I spoke English (translated into Chinese and spoken aloud).
    let mine: Bool
}

/// Hands microphone audio to the current recognition request. Called from the audio thread.
final class AudioFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var muted = false

    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); request = r; lock.unlock()
    }

    func setMuted(_ m: Bool) {
        lock.lock(); muted = m; lock.unlock()
    }

    func append(_ b: AVAudioPCMBuffer) {
        lock.lock()
        let r = muted ? nil : request
        lock.unlock()
        r?.append(b)
    }
}

final class SpeechDone: NSObject, AVSpeechSynthesizerDelegate {
    var onFinish: (() -> Void)?
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.onFinish?() }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.onFinish?() }
    }
}

@MainActor
@Observable
final class LiveListener {
    enum Direction: String, CaseIterable, Identifiable {
        case theyChinese, meEnglish
        var id: String { rawValue }
    }

    var direction: Direction = .theyChinese {
        didSet {
            guard oldValue != direction else { return }
            updateConfig()
            if running { commit(restart: true) }
        }
    }
    var running = false
    var partial = ""
    var lines: [Utterance] = []
    var status: String?
    var callActive = false
    var level: Float = 0
    var speakAloud = true
    var target = "en"
    var config: TranslationSession.Configuration?

    private let engine = AVAudioEngine()
    private let feed = AudioFeed()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0
    private var silenceTimer: Timer?
    private let synth = AVSpeechSynthesizer()
    private let speechDone = SpeechDone()
    private let callObserver = CXCallObserver()
    private var observers: [NSObjectProtocol] = []

    init() {
        synth.delegate = speechDone
        speechDone.onFinish = { [weak self] in self?.finishedSpeaking() }
        let o = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                       object: nil, queue: .main) { [weak self] n in
            let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor in self?.interrupted(began: raw == AVAudioSession.InterruptionType.began.rawValue) }
        }
        observers.append(o)
        updateConfig()
    }

    func checkCall() {
        callActive = callObserver.calls.contains { !$0.hasEnded }
    }

    private func updateConfig() {
        let src = direction == .theyChinese ? "zh-Hans" : "en"
        let dst = direction == .theyChinese ? target : "zh-Hans"
        config = TranslationSession.Configuration(source: Locale.Language(identifier: src),
                                                  target: Locale.Language(identifier: dst))
    }

    // MARK: Start / stop

    func start() async {
        status = nil
        checkCall()
        updateConfig()

        let speechOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        guard speechOK else {
            status = "Allow Speech Recognition for Roshe Lens in Settings › Privacy & Security › Speech Recognition."
            return
        }
        let micOK = await AVAudioApplication.requestRecordPermission()
        guard micOK else {
            status = "Allow the Microphone for Roshe Lens in Settings › Privacy & Security › Microphone."
            return
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
        } catch {
            status = "iPhone refused to give Roshe Lens the microphone (\(error.localizedDescription)). During a SIM call, iOS keeps the microphone for the Phone app."
            return
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            status = "No microphone sound is available. During a SIM call, iOS keeps the microphone for the Phone app."
            return
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format,
                         block: LiveListener.makeTap(feed: feed) { [weak self] v in
                             Task { @MainActor in self?.level = v }
                         })
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            status = "The microphone couldn't start (\(error.localizedDescription)). If a call is active, this is the iPhone limit."
            return
        }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        beginTask()
    }

    func stop() {
        guard running else { return }
        commit(restart: false)
        running = false
        silenceTimer?.invalidate()
        generation += 1
        task?.cancel()
        task = nil
        feed.set(nil)
        request = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        synth.stopSpeaking(at: .immediate)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
        level = 0
    }

    private func interrupted(began: Bool) {
        if began {
            checkCall()
            if running {
                stop()
                status = callActive
                    ? "iOS took the microphone away because a call started. This is the iPhone limit: no app can hear SIM calls."
                    : "iOS took the microphone away (another app or a call). Tap Start to listen again."
            }
        }
    }

    // MARK: Recognition

    nonisolated static func makeTap(feed: AudioFeed,
                                    onLevel: @escaping @Sendable (Float) -> Void) -> AVAudioNodeTapBlock {
        var counter = 0
        return { buffer, _ in
            feed.append(buffer)
            counter += 1
            guard counter % 4 == 0, let ch = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            guard n > 0 else { return }
            var sum: Float = 0
            for i in 0..<n { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(n))
            onLevel(min(1, rms * 12))
        }
    }

    private func beginTask() {
        generation += 1
        let gen = generation
        task?.cancel()
        task = nil

        let locale = Locale(identifier: direction == .theyChinese ? "zh-CN" : "en-US")
        guard let rec = SFSpeechRecognizer(locale: locale), rec.isAvailable else {
            status = "Speech recognition for this language isn't available right now. Check your internet connection."
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        feed.set(req)
        partial = ""

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.generation == gen, self.running else { return }
                if let text, !text.isEmpty {
                    self.partial = text
                    self.armSilenceTimer()
                }
                if isFinal {
                    self.commit(restart: true)
                } else if failed {
                    // Recognition stops after silence or about a minute; start a new round.
                    self.commit(restart: false)
                    try? await Task.sleep(for: .milliseconds(300))
                    if self.running, self.generation == gen { self.beginTask() }
                }
            }
        }
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.commit(restart: true) }
        }
    }

    /// Ends the current sentence and sends it for translation.
    private func commit(restart: Bool) {
        silenceTimer?.invalidate()
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        partial = ""
        if !text.isEmpty {
            lines.append(Utterance(original: text, translated: nil, mine: direction == .meEnglish))
            if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        }
        if restart, running { beginTask() }
    }

    // MARK: Translation

    func translateLoop(_ session: TranslationSession) async {
        let wantMine = direction == .meEnglish
        while !Task.isCancelled {
            if let i = lines.firstIndex(where: { $0.translated == nil && $0.mine == wantMine }) {
                let id = lines[i].id
                let text = lines[i].original
                do {
                    let r = try await session.translate(text)
                    if let j = lines.firstIndex(where: { $0.id == id }) {
                        lines[j].translated = r.targetText
                        if wantMine, speakAloud { say(r.targetText) }
                    }
                } catch {
                    if Task.isCancelled { return }
                    if let j = lines.firstIndex(where: { $0.id == id }) { lines[j].translated = "(not translated)" }
                    status = "Translation failed. Download Chinese and English in the Translate app, then try again."
                    try? await Task.sleep(for: .seconds(1))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    // MARK: Speaking Chinese aloud

    func say(_ chinese: String) {
        // Stop listening while the phone talks, so it doesn't hear itself.
        feed.setMuted(true)
        partial = ""
        silenceTimer?.invalidate()
        let u = AVSpeechUtterance(string: chinese)
        u.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        u.rate = 0.46
        synth.speak(u)
    }

    private func finishedSpeaking() {
        guard !synth.isSpeaking else { return }
        feed.setMuted(false)
        if running { beginTask() }
    }
}

// MARK: - Screen

struct ListenView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var listener = LiveListener()

    var body: some View {
        @Bindable var listener = listener
        VStack(spacing: 12) {
            HStack {
                Button {
                    listener.stop()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color.goldLight)
                        .frame(width: 40, height: 40)
                        .background(Color.panel, in: Circle())
                }
                Spacer()
                Text("LIVE LISTEN")
                    .font(.system(size: 17, weight: .bold, design: .serif))
                    .tracking(2)
                    .foregroundStyle(LinearGradient(colors: [.goldLight, .gold], startPoint: .top, endPoint: .bottom))
                Spacer()
                Button { listener.lines.removeAll() } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.goldLight)
                        .frame(width: 40, height: 40)
                        .background(Color.panel, in: Circle())
                }
                .accessibilityLabel("Clear")
            }

            Picker("Who is speaking", selection: $listener.direction) {
                Text("They speak Chinese").tag(LiveListener.Direction.theyChinese)
                Text("I speak English").tag(LiveListener.Direction.meEnglish)
            }
            .pickerStyle(.segmented)

            if listener.callActive {
                Label("A phone call is active. Watch the sound meter: if it stays flat, iOS is blocking the call audio.",
                      systemImage: "phone.fill")
                    .statusStyle()
            }
            if let s = listener.status {
                Label(s, systemImage: "exclamationmark.triangle").statusStyle()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if listener.lines.isEmpty && listener.partial.isEmpty {
                            Text(listener.direction == .theyChinese
                                 ? "Tap Start. Chinese speech appears here with the English underneath."
                                 : "Tap Start and speak English. The Chinese is shown and spoken aloud.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.top, 30)
                                .frame(maxWidth: .infinity)
                                .multilineTextAlignment(.center)
                        }
                        ForEach(listener.lines) { line in
                            LineCard(line: line) { listener.say($0) }
                        }
                        if !listener.partial.isEmpty {
                            Text(listener.partial)
                                .font(.title3)
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 4)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                }
                .onChange(of: listener.lines.count) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: listener.partial) { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: listener.lines.last?.translated) { proxy.scrollTo("bottom", anchor: .bottom) }
            }

            if listener.direction == .meEnglish {
                Toggle("Speak my replies aloud in Chinese", isOn: $listener.speakAloud)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .tint(.gold)
            }

            // Sound meter: shows whether the microphone is getting any sound.
            HStack(spacing: 8) {
                Image(systemName: "waveform").foregroundStyle(Color.gold)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.panel)
                        Capsule().fill(LinearGradient(colors: [.gold, .goldLight], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(4, g.size.width * CGFloat(listener.level)))
                            .animation(.linear(duration: 0.08), value: listener.level)
                    }
                }
                .frame(height: 8)
            }

            Button {
                if listener.running {
                    listener.stop()
                } else {
                    listener.target = state.target
                    Task { await listener.start() }
                }
            } label: {
                Label(listener.running ? "Stop" : "Start listening",
                      systemImage: listener.running ? "stop.fill" : "mic.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(LinearGradient(colors: [.goldLight, .gold], startPoint: .top, endPoint: .bottom),
                                in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(Color.ink)
            }
        }
        .padding(16)
        .background(Color.ink.ignoresSafeArea())
        .translationTask(listener.config) { session in
            await listener.translateLoop(session)
        }
        .onAppear { listener.checkCall() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            listener.checkCall()
        }
    }
}

private struct LineCard: View {
    let line: Utterance
    let replay: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(line.original)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.6))
                .textSelection(.enabled)
            HStack(alignment: .top) {
                Text(line.translated ?? "…")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(line.mine ? Color.goldLight : .white)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                if line.mine, let t = line.translated {
                    Button { replay(t) } label: {
                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.gold)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(line.mine ? Color.gold.opacity(0.4) : .clear))
    }
}
