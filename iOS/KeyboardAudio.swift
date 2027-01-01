import AVFoundation
import SottoCore

/// The app keeps a single input tap alive while the keyboard session is open.
/// Only an explicitly started clip has a writer.
@MainActor
final class KeyboardAudio {
    enum Event: Sendable {
        case ready
        case writing(UUID)
        case failed(String)
    }

    private let engine = AVAudioEngine()
    private let input = KeyboardInput()
    private var tapInstalled = false
    private var configurationObserver: NSObjectProtocol?

    func start(_ event: @escaping @MainActor @Sendable (Event) -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)
        do {
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw SottoError("The microphone has no audio input.")
            }
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [input] buffer, time in
                if let update = input.receive(buffer, at: time) {
                    Task { @MainActor in event(update) }
                }
            }
            tapInstalled = true
            try engine.start()
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { _ in
                Task { @MainActor in event(.failed("The audio route changed. Start a new keyboard session.")) }
            }
        } catch {
            do { try stop() }
            catch let cleanup { throw SottoError("\(error.localizedDescription) \(cleanup.localizedDescription)") }
            throw error
        }
    }

    func record(id: UUID, at url: URL) throws {
        guard engine.isRunning else { throw SottoError("The keyboard microphone has stopped.") }
        let format = engine.inputNode.outputFormat(forBus: 0)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            // AAC takes a total rate. Stereo inputs need the voice recording rate for each channel.
            AVEncoderBitRateKey: Configuration.defaultAudioBitRate * Int(format.channelCount)
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        try input.begin(id: id, file: file)
    }

    func finish() throws -> Double { try input.finish() }

    func stop() throws {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// The audio callback and the main actor share the writer only under this lock.
/// Finish detaches it before the note library can read the completed AAC file.
private final class KeyboardInput: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    private var clip: (id: UUID, file: AVAudioFile, start: UInt64)?
    private var frames: AVAudioFramePosition = 0
    private var failure: Error?

    func begin(id: UUID, file: AVAudioFile) throws {
        try lock.withLock {
            guard clip == nil else { throw SottoError("A keyboard recording is already in progress.") }
            frames = 0
            clip = (id, file, mach_absolute_time())
        }
    }

    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) -> KeyboardAudio.Event? {
        lock.withLock {
            guard buffer.frameLength > 0, failure == nil else { return nil }
            if !ready {
                ready = true
                return .ready
            }
            guard let clip else { return nil }
            do {
                // The tap can deliver a buffer that began before the user tapped Record.
                guard time.isHostTimeValid else { throw SottoError("Microphone audio has no timestamp.") }
                guard time.hostTime >= clip.start else { return nil }
                guard buffer.format == clip.file.processingFormat else { throw SottoError("The microphone format changed.") }
                let first = frames == 0
                try clip.file.write(from: buffer)
                frames += AVAudioFramePosition(buffer.frameLength)
                return first ? .writing(clip.id) : nil
            } catch {
                failure = error
                return .failed(error.localizedDescription)
            }
        }
    }

    func finish() throws -> Double {
        try lock.withLock {
            guard let clip else { throw SottoError("There is no keyboard recording to finish.") }
            defer { self.clip = nil }
            if let failure { throw failure }
            let duration = Double(frames) / clip.file.processingFormat.sampleRate
            guard duration > 0 else { throw SottoError("No microphone audio arrived before recording stopped.") }
            return duration
        }
    }
}
