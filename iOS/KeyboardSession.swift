import AVFoundation
import Combine
import SottoCore

/// The app owns the microphone, the notes and the Groq request. The keyboard
/// can control the current session and claim its latest result.
@MainActor
final class KeyboardSession: ObservableObject {
    static let idleMinutes = 5
    private static let sessionSeconds = TimeInterval(idleMinutes * 60)
    private let channel: DictationChannel
    private let audio = KeyboardAudio()
    private let library: NoteLibrary
    private let model: String
    private let language: String?
    private let recordingLimit: TimeInterval
    private let onEnd: (String?) -> Void

    @Published private var message: DictationMessage?
    var status: DictationStatus? {
        if case .status(let status) = message { return status }
        return nil
    }
    private(set) var note: RecordingRecord?
    private var observer: DictationChannel.Observation?
    private var checks: DictationChannel.Observation?
    private var visibility: DictationChannel.Observation?
    private var deadline: Task<Void, Never>? { willSet { deadline?.cancel() } }
    private var visibilityDeadline: Task<Void, Never>? { willSet { visibilityDeadline?.cancel() } }
    private var upload: Task<Void, Never>?
    private var resultNoteID: String?
    @Published private(set) var ended = false

    init(library: NoteLibrary, model: String, language: String?, limit: TimeInterval, onEnd: @escaping (String?) -> Void) throws {
        self.library = library
        self.model = model
        self.language = language
        recordingLimit = min(limit, Self.sessionSeconds)
        self.onEnd = onEnd
        channel = try DictationChannel()
        try channel.clear()
        observer = try channel.observe { [weak self] in self?.receive() }
        checks = try channel.observeStatusChecks { [weak self] in self?.confirmStatus() }
        try audio.start { [weak self] event in self?.audioChanged(event) }
        deadline = endAfter(Configuration.microphoneStartTimeout, error: "The keyboard microphone did not start.")
    }

    private func endAfter(_ duration: Duration, error: String?) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: duration, tolerance: .zero) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.end(error: error)
        }
    }

    private func keyboardIsVisible(_ request: UUID) {
        guard !ended, let status, case .recording(request, _) = status.phase else { return }
        visibilityDeadline = endAfter(.seconds(DictationChannel.requestLifetime), error: nil)
        confirmStatus()
    }

    private func confirmStatus() {
        guard !ended, let status else { return }
        do { try channel.signalPresence(status.id) }
        catch { end(error: error.localizedDescription) }
    }

    private func show(_ phase: DictationStatus.Phase) {
        guard !ended else { return }
        let seconds: Double
        if case .recording = phase { seconds = recordingLimit }
        else { seconds = Self.sessionSeconds }
        let next = DictationStatus(id: UUID(), phase: phase, expires: Date().addingTimeInterval(seconds))
        do {
            try channel.replace(message, with: .status(next))
            message = .status(next)
            deadline = endAfter(.seconds(seconds), error: nil)
        } catch { end(error: error.localizedDescription) }
    }

    private func audioChanged(_ event: KeyboardAudioInput.Event) {
        guard !ended else { return }
        switch event {
        case .ready:
            show(.ready)
        case .writing(let id):
            guard let note, case .request(id, .record, let expires) = message else { return }
            guard expires > Date() else { end(error: "The keyboard request expired."); return }
            do {
                visibility = try channel.observePresence(id) { [weak self] in self?.keyboardIsVisible(id) }
                show(.recording(request: id, started: note.startedAt))
                keyboardIsVisible(id)
            } catch { end(error: error.localizedDescription) }
        case .failed(let message):
            end(error: message)
        }
    }

    private func receive() {
        guard !ended else { return }
        do {
            guard let request = try channel.read() else { return }
            if case .request(let id, .record, _) = message, case .request(id, .end, _) = request {
                end(error: nil)
                return
            }
            guard let status, let action = try request.action(for: status, now: Date()) else { return }
            message = request
            switch action {
            case .record:
                let recording = try library.create(model: model, language: language)
                do {
                    guard request.expires > Date() else { throw SottoError("The keyboard request expired.") }
                    try audio.record(id: status.id, at: library.archive.audioURL(recording))
                } catch {
                    try library.interruptRecording(recording, error: error)
                    throw error
                }
                note = recording
                deadline = endAfter(.seconds(request.expires.timeIntervalSinceNow), error: "The keyboard received no microphone audio.")
            case .stop:
                let recording = try finishClip()
                show(.transcribing)
                guard !ended else { return }
                upload = Task { await transcribe(recording, for: status.id) }
            case .save:
                _ = try finishClip()
                show(.ready)
            case .dismiss:
                resultNoteID = nil
                show(.ready)
            case .end:
                end(error: nil)
            }
        } catch { end(error: error.localizedDescription) }
    }

    private func finishClip() throws -> RecordingRecord {
        guard let note else { throw SottoError("No keyboard recording is active.") }
        visibility = nil
        visibilityDeadline = nil
        defer { self.note = nil }
        try library.finishRecording(note, recordingError: nil, stop: audio.finish)
        return note
    }

    private func transcribe(_ recording: RecordingRecord, for id: UUID) async {
        defer { upload = nil }
        await library.process(ids: [recording.id], key: {
            #if DEBUG && targetEnvironment(simulator)
            if Self.usesFixture { return "keyboard-fixture" }
            #endif
            return try GroqKeychain.read()
        }) { url, key, record in
            #if DEBUG && targetEnvironment(simulator)
            if Self.usesFixture {
                guard try AVAudioFile(forReading: url).length > 0 else { throw SottoError("Empty keyboard audio.") }
                // Leave time for the simulator test to change focus during transcription.
                try await Task.sleep(for: .seconds(3))
                return TranscriptionResult(text: "Hello from Sotto.", rawResponse: Data(#"{"text":"Hello from Sotto."}"#.utf8),
                                           milliseconds: 1, requestID: "keyboard-fixture")
            }
            #endif
            return try await GroqClient().transcribe(file: url, key: key, record: record, trimWhitespace: Configuration.defaultTrimWhitespace)
        }
        guard !ended, !Task.isCancelled else { return }
        guard let completed = library.notes.first(where: { $0.id == recording.id }), completed.status == "complete" else {
            show(.error("Transcription failed. Open the saved note in Sotto to retry."))
            return
        }
        do {
            let text = try library.machineTranscript(for: completed)
            if text.isEmpty { show(.error("No speech detected. Your recording is in Sotto.")) }
            else {
                resultNoteID = completed.id
                show(.transcript(recording: id, text: text))
            }
        } catch { end(error: error.localizedDescription) }
    }

    #if DEBUG && targetEnvironment(simulator)
    static let usesFixture = ProcessInfo.processInfo.arguments.contains("--keyboard-fixture")
    #endif

    func notesDeleted(_ ids: Set<String>) {
        if let resultNoteID, ids.contains(resultNoteID) {
            self.resultNoteID = nil
            show(.ready)
        }
    }

    func end(error: String?) {
        guard !ended else { return }
        ended = true
        deadline = nil
        observer = nil
        checks = nil
        upload?.cancel()
        var errors = [error].compactMap { $0 }
        if note != nil {
            do { _ = try finishClip() }
            catch {
                // Finishing an interrupted note can report the same write error as the input tap.
                if errors.first != error.localizedDescription { errors.append(error.localizedDescription) }
            }
        }
        do { try audio.stop() }
        catch { errors.append(error.localizedDescription) }
        do { try channel.clear() }
        catch { errors.append(error.localizedDescription) }

        // Keep the library open until cancellation has persisted the note's final status.
        let failure = errors.isEmpty ? nil : errors.joined(separator: "\n")
        Task { [upload, onEnd] in
            await upload?.value
            onEnd(failure)
        }
    }
}
