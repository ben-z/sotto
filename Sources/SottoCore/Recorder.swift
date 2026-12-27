import AVFoundation
import Foundation

@MainActor
public final class Recorder: NSObject, AVAudioRecorderDelegate {
    private var recorder: AVAudioRecorder?
    public var onUnexpectedStop: ((String?) -> Void)?
    #if os(macOS)
    private var capture: MicrophoneCapture?
    #endif
    public override init() { super.init() }

    public static func requestPermission() async -> Bool {
        #if os(iOS)
        await AVAudioApplication.requestRecordPermission()
        #else
        await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    nonisolated static func settings(bitRate: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
    }

    func startDictation(at url: URL, bitRate: Int, microphone: Microphone?,
                        onSelected: @escaping @MainActor @Sendable (String) -> Void,
                        onReady: @escaping @MainActor @Sendable () -> Void,
                        onStop: @escaping @MainActor @Sendable (String?) -> Void) throws {
        #if os(macOS)
        guard capture == nil else { throw SottoError("Already recording.") }
        let capture = MicrophoneCapture(onReady: onReady, onFailure: onStop)
        self.capture = capture
        capture.start(at: url, bitRate: bitRate, microphone: microphone, onSelected: onSelected)
        #else
        onUnexpectedStop = onStop
        try start(at: url, bitRate: bitRate)
        onReady()
        #endif
    }

    func stopDictation() async throws -> Double? {
        #if os(macOS)
        guard let capture else { throw SottoError("No active recording.") }
        defer { self.capture = nil }
        return try await capture.stop()
        #else
        return try stop()
        #endif
    }

    public func start(at url: URL, bitRate: Int) throws {
        guard recorder == nil else { throw SottoError("Already recording.") }
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        do {
            let value = try AVAudioRecorder(url: url, settings: Self.settings(bitRate: bitRate))
            value.delegate = self
            guard value.record() else { throw SottoError("Microphone recording could not start at \(url.path).") }
            recorder = value
        } catch {
            #if os(iOS)
            do { try AVAudioSession.sharedInstance().setActive(false) }
            catch let cleanupError {
                throw SottoError("\(error.localizedDescription)\nThe audio session could not be deactivated: \(cleanupError.localizedDescription)")
            }
            #endif
            throw error
        }
    }

    public func stop() throws -> Double {
        guard let value = recorder else { throw SottoError("No active recording.") }
        let duration = value.currentTime
        value.delegate = nil
        value.stop()
        recorder = nil
        #if os(iOS)
        try AVAudioSession.sharedInstance().setActive(false)
        #endif
        return duration
    }

    nonisolated public func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            self.onUnexpectedStop?(flag ? nil : "Audio recording ended unsuccessfully.")
        }
    }

    nonisolated public func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        let message = error?.localizedDescription ?? "Audio encoder failed."
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            self.onUnexpectedStop?(message)
        }
    }
}
