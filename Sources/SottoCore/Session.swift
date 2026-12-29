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
    private var upload: Task<Void, Never>?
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
            guard !cancelled, !Task.isCancelled else { change(.idle, "Cancelled before recording"); return }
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
            if cancelled || Task.isCancelled {
                saveCancellation(record)
                return
            }
            record.status = "transcribing"
            try archive.save(record)
        } catch {
            if preparing && !FileManager.default.fileExists(atPath: archive.audioURL(record).path) {
                self.record = nil
                fail(error)
            } else {
                saveFailure(error, for: record)
            }
            return
        }

        let task = Task { await transcribe(record) }
        upload = task
        change(.transcribing, "Transcribing · \(record.id)")
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func transcribe(_ recording: RecordingRecord) async {
        defer { upload = nil }
        var record = recording
        do {
            try Task.checkCancellation()
            let result = try await GroqClient().transcribe(file: archive.audioURL(record), key: GroqKeychain.read(),
                                                           record: record, trimWhitespace: configuration.trimWhitespace)
            try Task.checkCancellation()
            try archive.complete(&record, with: result)
            guard !Task.isCancelled else {
                self.record = nil
                change(.idle, "Transcript saved · Delivery cancelled · \(record.id)")
                return
            }
            guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.record = nil
                change(.idle, "No speech recognized; audio retained · \(record.id)")
                return
            }
            lastTranscript = result.text
            try onTranscript?(result.text)
            self.record = nil
            change(.idle, "Saved · \(record.id) · \(result.milliseconds) ms")
        } catch {
            if Task.isCancelled && record.status != "complete" { saveCancellation(record) }
            else { saveFailure(error, for: record) }
        }
    }

    private func saveCancellation(_ recording: RecordingRecord) {
        var record = recording
        record.status = "cancelled"
        do {
            try archive.save(record)
            self.record = nil
            change(.idle, "Cancelled; audio retained · \(record.id)")
        } catch { fail(error) }
    }

    private func saveFailure(_ error: Error, for recording: RecordingRecord) {
        var record = recording
        let message = record.status == "complete"
            ? "Transcript saved; delivery failed: \(error.localizedDescription)"
            : error.localizedDescription
        if record.status != "complete" { record.status = "failed" }
        record.error = message
        do {
            try archive.save(record)
            change(.error, message)
        } catch {
            fail(SottoError("\(message) · Could not save failure metadata: \(error.localizedDescription). Check \(archive.audioURL(record).path)."))
        }
    }

    public func cancel() async {
        cancelled = true
        if let upload {
            upload.cancel()
            await upload.value
        } else {
            await finish()
        }
    }
}
