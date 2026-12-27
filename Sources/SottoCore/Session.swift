import Combine
import Foundation

@MainActor
public final class Session: ObservableObject {
    public enum State: String { case idle, preparing, recording, stopping, transcribing, error }
    @Published public private(set) var state: State = .idle
    @Published public private(set) var message = "Ready"
    @Published public private(set) var lastTranscript = ""
    /// Display only. Device names can contain personal information.
    public private(set) var microphoneName: String?
    public var onMicrophoneSelected: (() -> Void)?
    public var onChange: (() -> Void)?
    public var onTranscript: ((String) throws -> Void)?
    public let configuration: Configuration
    public let archive: Archive
    private let recorder = Recorder()
    public var activeRecordingID: String? {
        state == .recording || state == .stopping || state == .transcribing ? record?.id : nil
    }
    public var retainedRecordingID: String? { record?.id }
    private var record: RecordingRecord?
    private var upload: Task<TranscriptionResult, Error>?
    private var deadline: Task<Void, Never>?
    private var cancelled = false

    public init(configuration: Configuration) throws {
        try configuration.validate()
        self.configuration = configuration
        archive = try Archive(directory: configuration.recordingsURL)
    }

    private func change(_ state: State, _ message: String) {
        if state != .preparing && state != .recording { microphoneName = nil }
        self.state = state; self.message = message; onChange?()
    }

    private func fail(_ error: Error) { change(.error, error.localizedDescription) }

    public func begin() async {
        guard state == .idle || state == .error else { return }
        cancelled = false
        record = nil
        change(.preparing, "Waiting for microphone")
        do {
            _ = try GroqKeychain.read() // Fail before recording when credentials are missing.
            guard await Recorder.requestPermission() else { throw SottoError("Microphone permission denied. Enable Sotto in System Settings > Privacy & Security > Microphone.") }
            guard !cancelled else { change(.idle, "Cancelled before recording"); return }
            let note = archive.pendingRecord(model: configuration.model, language: configuration.language, prompt: "", contextTerms: [])
            record = note
            setDeadline(after: Configuration.microphoneStartTimeout, error: "No microphone signal. Check that your microphone is connected and unmuted, or choose another input in Sotto Settings.")
            try recorder.startDictation(at: archive.audioURL(note), bitRate: configuration.audioBitRate,
                                       microphone: configuration.microphone, onSelected: { [weak self] name in
                guard let self, self.state == .preparing, self.record?.id == note.id else { return }
                self.microphoneName = name.split(whereSeparator: \.isNewline).joined(separator: " ")
                self.onMicrophoneSelected?()
            }, onReady: { [weak self] in
                self?.microphoneReady(for: note)
            }, onStop: { [weak self] error in
                self?.recorderStopped(id: note.id, error: error)
            })
        } catch {
            deadline?.cancel(); deadline = nil
            record = nil
            fail(error)
        }
    }

    private func microphoneReady(for note: RecordingRecord) {
        guard state == .preparing, record?.id == note.id else { return }
        do { try archive.save(note) }
        catch { recorderStopped(id: note.id, error: error.localizedDescription); return }
        setDeadline(after: .seconds(configuration.maxRecordingSeconds), error: nil)
        change(.recording, "Recording · \(note.id)")
    }

    private func recorderStopped(id: String, error: String?) {
        Task {
            guard self.record?.id == id else { return }
            await self.finish(recordingError: error)
        }
    }

    private func setDeadline(after duration: Duration, error: String?) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration, tolerance: .zero) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.deadline = nil
            await self?.finish(recordingError: error)
        }
    }

    public func finish(recordingError: String? = nil) async {
        guard state == .preparing || state == .recording else { return }
        let preparing = state == .preparing
        if preparing { cancelled = true }
        guard var record else { return } // Permission request still pending.
        deadline?.cancel(); deadline = nil
        defer { upload = nil }
        change(.stopping, "Stopping microphone")
        do {
            record.durationSeconds = try await recorder.stopDictation()
            if let recordingError { throw SottoError(recordingError) }
            guard record.durationSeconds != nil else {
                guard preparing else { throw SottoError("The recorder stopped without saving audio.") }
                self.record = nil
                change(.idle, "Stopped before the microphone was ready")
                return
            }
            record.audioBytes = try archive.audioURL(record).resourceValues(forKeys: [.fileSizeKey]).fileSize
            if cancelled {
                record.status = "cancelled"
                try archive.save(record)
                self.record = nil
                change(.idle, "Cancelled; audio retained · \(record.id)")
                return
            }
            change(.transcribing, "Transcribing · \(record.id)")
            record.status = "transcribing"
            try archive.save(record)
            let key = try GroqKeychain.read()
            let file = archive.audioURL(record)
            let model = record.model, language = record.language, prompt = record.prompt
            let trimWhitespace = configuration.trimWhitespace
            let task = Task { try await GroqClient().transcribe(file: file, key: key, model: model, language: language, prompt: prompt, trimWhitespace: trimWhitespace) }
            upload = task
            let result = try await task.value
            try Task.checkCancellation()
            guard !task.isCancelled else { throw CancellationError() }
            try archive.complete(&record, with: result)
            lastTranscript = result.text
            // Files are safely persisted before clipboard/paste delivery.
            let hasText = !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            do { if hasText { try onTranscript?(result.text) } }
            catch {
                record.error = "Transcript saved; delivery failed: \(error.localizedDescription)"
                try archive.save(record)
                throw SottoError(record.error!)
            }
            change(.idle, hasText ? "Saved · \(record.id) · \(result.milliseconds) ms" : "No speech recognized; audio retained · \(record.id)")
        } catch {
            if preparing && !FileManager.default.fileExists(atPath: archive.audioURL(record).path) {
                self.record = nil
                fail(error)
                return
            }
            if record.status == "cancelled" { fail(error); return }
            if record.status != "complete" { record.status = upload?.isCancelled == true ? "cancelled" : "failed" }
            record.error = error.localizedDescription
            do {
                try archive.save(record)
                if record.status == "cancelled" { change(.idle, "Cancelled; audio retained · \(record.id)") }
                else { fail(error) }
            }
            catch { fail(SottoError("Could not save failure metadata: \(error.localizedDescription). Audio remains at \(archive.audioURL(record).path).")) }
        }
        self.record = nil
    }

    public func cancel() async {
        cancelled = true
        if state == .transcribing { upload?.cancel(); return }
        await finish()
    }
}
