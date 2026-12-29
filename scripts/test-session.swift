import Foundation
import Darwin

// Compile with the production Session, Archive, and Configuration. Only device
// and service dependencies are fixtures, so the real deadline and save path run.
@MainActor final class Recorder {
    static weak var latest: Recorder?
    var waitForSignal = false
    var microphone: Microphone?
    var onSelected: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onUnexpectedStop: ((String?) -> Void)?
    var onFinishing: (() async -> Void)?
    var stopCount = 0
    private var url: URL?
    init() { Self.latest = self }
    static func requestPermission() async -> Bool { true }
    func startDictation(at url: URL, bitRate: Int, microphone: Microphone?,
                        onSelected: @escaping @MainActor @Sendable (String) -> Void,
                        onReady: @escaping @MainActor @Sendable () -> Void,
                        onStop: @escaping @MainActor @Sendable (String?) -> Void) throws {
        self.microphone = microphone
        self.onSelected = onSelected
        self.url = url
        self.onReady = onReady
        onUnexpectedStop = onStop
        if !waitForSignal { try signal() }
    }
    func signal() throws {
        guard let url, let onReady else { throw SottoError("No microphone waiting for a signal") }
        try Data([1]).write(to: url)
        onReady()
    }
    func stopDictation() async throws -> Double? {
        guard let url else { throw SottoError("Already stopped") }
        stopCount += 1
        self.url = nil
        await onFinishing?()
        return FileManager.default.fileExists(atPath: url.path) ? 1 : nil
    }
}
enum GroqKeychain { static func read() throws -> String { "fixture" } }
public struct TranscriptionResult: Sendable {
    let text: String
    let rawResponse: Data
    let milliseconds: Int
    let requestID: String?
}
@MainActor struct GroqClient {
    static var transcribeAudio: () async throws -> String = { "Deadline transcript" }

    func transcribe(file: URL, key: String, record: RecordingRecord, trimWhitespace: Bool) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        return TranscriptionResult(text: try await Self.transcribeAudio(), rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
}
@MainActor private func checkCancellationWriteFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
    await session.begin()
    guard session.state == .recording, let id = session.activeRecordingID else {
        throw SottoError("The cancellation fixture did not start recording")
    }
    let metadata = root.appendingPathComponent("\(id).json")
    let original = try Data(contentsOf: metadata)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
    await session.cancel()
    guard session.state == .error, session.activeRecordingID == nil, session.retainedRecordingID == id else {
        throw SottoError("A stopped recording remained active after its cancelled status could not be saved")
    }
    guard try Data(contentsOf: metadata) == original,
          try Data(contentsOf: root.appendingPathComponent("\(id).m4a")) == Data([1]) else {
        throw SottoError("Cancellation write failure changed the retained recording")
    }
}

@main struct SessionTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await silenceAndDeliveryFailure(in: root.appendingPathComponent("delivery"))
        try await cancelUpload(in: root.appendingPathComponent("cancel"), cancelCaller: false)
        try await cancelUpload(in: root.appendingPathComponent("caller"), cancelCaller: true)
        var configuration = Configuration(recordingsDirectory: root.path)
        configuration.maxRecordingSeconds = 1
        let session = try Session(configuration: configuration)
        var delivered = ""
        session.onTranscript = { delivered = $0 }
        await session.begin()
        try await Task.sleep(for: .seconds(2))
        guard session.state == .idle, session.lastTranscript == "Deadline transcript", delivered == "Deadline transcript" else {
            throw SottoError("Automatic stop discarded a successful transcription")
        }
        try await checkCancellationWriteFailure()
        let transcripts = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "txt" }
        guard transcripts.count == 1,
              try String(contentsOf: transcripts[0], encoding: .utf8) == "Deadline transcript" else {
            throw SottoError("Automatic stop did not persist the successful transcription")
        }
        try await currentRecorderCallbackFinishesRecording(in: root)
        try await delayedCallbackPreservesReplacementRecording(in: root)
        try await cancelledExpiredDeadlinePreservesReplacementRecording(in: root)
        try await delayedMicrophone(in: root.appendingPathComponent("startup"))
        try await microphoneDisplay(in: root.appendingPathComponent("input"))
        try await silentMicrophone(in: root.appendingPathComponent("muted"))
        try await cancelWhileSaving(in: root.appendingPathComponent("closing"))
        try await failedRecording(in: root.appendingPathComponent("failed"))
        print("Session startup, deadlines, callback ownership, and transcript persistence checks passed.")
    }

    @MainActor private static func cancelUpload(in root: URL, cancelCaller: Bool) async throws {
        let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
        let (started, signal) = AsyncStream<Void>.makeStream()
        let original = GroqClient.transcribeAudio
        defer { GroqClient.transcribeAudio = original }
        GroqClient.transcribeAudio = {
            signal.finish()
            // Simulate an upload returning a result despite cancellation.
            do { try await Task.sleep(for: .seconds(2)) }
            catch is CancellationError { return "Late transcript" }
            throw SottoError("Cancellation did not reach the upload")
        }
        var delivered = false
        session.onTranscript = { _ in delivered = true }
        await session.begin()
        guard let id = session.activeRecordingID else { throw SottoError("Missing recording") }
        let finish = Task { await session.finish() }
        for await _ in started {}
        if cancelCaller { finish.cancel() }
        else {
            await session.cancel()
            guard session.state == .idle else { throw SottoError("Cancel returned before saving the recording") }
        }
        await finish.value
        let note = try readRecord(id, in: root)
        guard session.state == .idle, !delivered, session.lastTranscript.isEmpty,
              note.status == "cancelled", note.audioBytes == 1,
              try Data(contentsOf: session.archive.audioURL(note)) == Data([1]),
              !FileManager.default.fileExists(atPath: session.archive.transcriptURL(note).path) else {
            throw SottoError("An upload cancellation lost audio or published a late transcript")
        }
    }

    @MainActor private static func silenceAndDeliveryFailure(in root: URL) async throws {
        let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
        let original = GroqClient.transcribeAudio
        defer { GroqClient.transcribeAudio = original }
        var deliveries = 0
        session.onTranscript = { _ in deliveries += 1 }
        await session.begin()
        await session.finish()
        GroqClient.transcribeAudio = { "  \n" }
        await session.begin()
        await session.finish()
        guard deliveries == 1, session.lastTranscript == "Deadline transcript", session.state == .idle else {
            throw SottoError("Silence replaced the last usable transcript")
        }
        GroqClient.transcribeAudio = { "Saved text" }
        await session.begin()
        guard let id = session.activeRecordingID else { throw SottoError("Missing recording") }
        var savedBeforeDelivery = false
        session.onTranscript = { text in
            let note = try readRecord(id, in: root)
            let persisted = try String(contentsOf: session.archive.transcriptURL(note), encoding: .utf8)
            savedBeforeDelivery = note.status == "complete" && persisted == text
            throw SottoError("Clipboard unavailable")
        }
        await session.finish()
        let note = try readRecord(id, in: root)
        guard savedBeforeDelivery, session.state == .error, note.status == "complete",
              note.error == "Transcript saved; delivery failed: Clipboard unavailable",
              session.lastTranscript == "Saved text" else {
            throw SottoError("Clipboard error changed the saved transcript or its completion status")
        }
    }

    private static func readRecord(_ id: String, in root: URL) throws -> RecordingRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecordingRecord.self, from: Data(contentsOf: root.appendingPathComponent("\(id).json")))
    }

    @MainActor private static func microphoneDisplay(in root: URL) async throws {
        let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
        guard let recorder = Recorder.latest else { throw SottoError("Missing recorder") }
        recorder.waitForSignal = true
        var labels: [String?] = []
        session.onMicrophoneSelected = { [weak session] in labels.append(session?.microphoneName) }
        await session.begin()
        guard let first = recorder.onSelected, session.microphoneName == nil else {
            throw SottoError("Sotto named an input before resolving the system default")
        }
        first("Headphones")
        guard session.state == .preparing, session.microphoneName == "Headphones" else {
            throw SottoError("The waiting indicator missed the resolved microphone")
        }
        try recorder.signal()
        first("Another input")
        guard session.state == .recording, session.microphoneName == "Headphones",
              !session.message.contains("Headphones") else {
            throw SottoError("The recording label changed inputs or exposed the device in the status log")
        }
        await session.cancel()
        guard session.microphoneName == nil else { throw SottoError("The microphone label remained after stopping") }
        await session.begin()
        guard let second = recorder.onSelected else { throw SottoError("Missing replacement input callback") }
        second("Built-in\nmicrophone")
        first("Headphones")
        guard labels == ["Headphones", "Built-in microphone"], session.microphoneName == "Built-in microphone" else {
            throw SottoError("A stale callback replaced the new system microphone label")
        }
        await session.finish()
        second("Built-in microphone")
        guard session.microphoneName == nil, labels.count == 2 else {
            throw SottoError("A cancelled startup restored a stale microphone label")
        }
    }

    @MainActor private static func delayedMicrophone(in root: URL) async throws {
        var config = Configuration(recordingsDirectory: root.path)
        config.microphone = Microphone(id: "headset", name: "Headset")
        config.maxRecordingSeconds = 1
        let session = try Session(configuration: config)
        guard let recorder = Recorder.latest else { throw SottoError("Missing recorder") }
        recorder.waitForSignal = true
        await session.begin()
        guard session.state == .preparing, session.activeRecordingID == nil,
              recorder.microphone == config.microphone, let stale = recorder.onReady, let select = recorder.onSelected else {
            throw SottoError("Sotto reported recording before the selected microphone delivered audio")
        }
        select("Renamed headset")
        guard session.microphoneName == "Renamed headset" else {
            throw SottoError("The saved label hid the current microphone name")
        }
        await session.finish()
        guard session.state == .idle, recorder.stopCount == 1,
              try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw SottoError("Early release left the microphone open or created an empty note")
        }
        await session.begin()
        stale()
        try await Task.sleep(for: .milliseconds(1200))
        guard session.state == .preparing, recorder.stopCount == 1 else {
            throw SottoError("A stale signal or the recording limit ended microphone preparation")
        }
        try recorder.signal()
        guard session.state == .recording, session.activeRecordingID != nil else {
            throw SottoError("Receiving audio did not start the recording")
        }
        try await Task.sleep(for: .seconds(2))
        guard session.state == .idle, recorder.stopCount == 2, session.lastTranscript == "Deadline transcript" else {
            throw SottoError("The recording limit did not start with the first signal")
        }
    }

    @MainActor private static func silentMicrophone(in root: URL) async throws {
        let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
        guard let recorder = Recorder.latest else { throw SottoError("Missing recorder") }
        recorder.waitForSignal = true
        await session.begin()
        try await Task.sleep(for: Configuration.microphoneStartTimeout + .seconds(1))
        guard session.state == .error, session.message.contains("No microphone signal"),
              session.retainedRecordingID == nil, recorder.stopCount == 1,
              try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw SottoError("A silent microphone did not stop cleanly with an actionable error")
        }
    }

    @MainActor private static func cancelWhileSaving(in root: URL) async throws {
        let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
        guard let recorder = Recorder.latest else { throw SottoError("Missing recorder") }
        recorder.onFinishing = { [weak session] in await session?.cancel() }
        await session.begin()
        guard let id = session.activeRecordingID else { throw SottoError("Missing recording") }
        await session.finish()
        let note = try readRecord(id, in: root)
        guard session.state == .idle, recorder.stopCount == 1, session.lastTranscript.isEmpty,
              note.status == "cancelled" else {
            throw SottoError("Cancelling during finalization lost the note or uploaded audio")
        }
    }

    @MainActor private static func failedRecording(in root: URL) async throws {
        let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
        guard let recorder = Recorder.latest else { throw SottoError("Missing recorder") }
        recorder.waitForSignal = true
        await session.begin()
        await session.finish(recordingError: "Headset unavailable")
        guard session.state == .error, session.message == "Headset unavailable", session.retainedRecordingID == nil,
              try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else {
            throw SottoError("An unavailable microphone left an empty note or hid its error")
        }
        await session.begin()
        try recorder.signal()
        guard let id = session.activeRecordingID else { throw SottoError("Missing recording") }
        try FileManager.default.removeItem(at: root.appendingPathComponent("\(id).m4a"))
        await session.finish(recordingError: "Encoder failed")
        let note = try readRecord(id, in: root)
        guard session.state == .error, note.status == "failed", note.error == "Encoder failed" else {
            throw SottoError("The encoder lost the file and left a note marked as recording")
        }
    }

    @MainActor private static func currentRecorderCallbackFinishesRecording(in root: URL) async throws {
        var id = ""
        weak var pending: Session?
        do {
            let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
            pending = session
            await session.begin()
            guard session.state == .recording, let recordingID = session.activeRecordingID,
                  let notify = Recorder.latest?.onUnexpectedStop else {
                throw SottoError("Recorder callback fixture did not begin recording")
            }
            id = recordingID
            notify(nil)
        }
        while pending != nil { await Task.yield() }
        guard try String(contentsOf: root.appendingPathComponent("\(id).txt"), encoding: .utf8) == "Deadline transcript" else {
            throw SottoError("The current recorder's completion callback did not save its transcription")
        }
    }

    @MainActor private static func delayedCallbackPreservesReplacementRecording(in root: URL) async throws {
        var replacementID = ""
        weak var pending: Session?
        do {
            let session = try Session(configuration: Configuration(recordingsDirectory: root.path))
            pending = session
            await session.begin()
            guard session.state == .recording, let originalID = session.activeRecordingID,
                  let notify = Recorder.latest?.onUnexpectedStop else {
                throw SottoError("Recorder callback fixture did not begin recording")
            }
            notify("Delayed encoder failure")
            // These same-actor fixture calls do not suspend, so the queued callback runs later.
            await session.cancel()
            await session.begin()
            guard session.state == .recording, let recordingID = session.activeRecordingID, recordingID != originalID else {
                throw SottoError("Recorder callback fixture did not replace the recording")
            }
            replacementID = recordingID
        }
        // The callback task retains the session until it has checked recording ownership.
        while pending != nil { await Task.yield() }
        let replacement = try readRecord(replacementID, in: root)
        guard replacement.status == "recording", replacement.error == nil else {
            throw SottoError("An earlier recorder's delayed callback changed the replacement recording")
        }
    }

    @MainActor private static func cancelledExpiredDeadlinePreservesReplacementRecording(in root: URL) async throws {
        var configuration = Configuration(recordingsDirectory: root.path)
        configuration.maxRecordingSeconds = 1
        let session = try Session(configuration: configuration)
        await session.begin()
        guard session.state == .recording, let originalID = session.activeRecordingID else {
            throw SottoError("Deadline cancellation fixture did not begin recording")
        }
        // Let the queued deadline enter its real sleep, then keep its expired
        // continuation off the MainActor until the recording has been replaced.
        await Task { @MainActor in }.value
        usleep(2_000_000)
        await session.cancel()
        await session.begin()
        guard session.state == .recording, let replacementID = session.activeRecordingID, replacementID != originalID else {
            throw SottoError("Deadline cancellation fixture did not replace the recording")
        }
        await Task { @MainActor in }.value
        guard session.state == .recording, session.activeRecordingID == replacementID else {
            throw SottoError("An earlier recording's cancelled expired deadline stopped the replacement recording")
        }
        let replacement = try readRecord(replacementID, in: root)
        guard replacement.status == "recording", replacement.error == nil else {
            throw SottoError("An earlier recording's cancelled expired deadline changed the replacement metadata")
        }
        await session.cancel()
    }
}
