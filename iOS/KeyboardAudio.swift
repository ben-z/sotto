import AVFoundation
import SottoCore

/// The app keeps a single input tap alive while the keyboard session is open.
/// Only an explicitly started clip has a writer.
@MainActor
final class KeyboardAudio {
    private let engine = AVAudioEngine()
    private let input = KeyboardAudioInput()
    private var tapInstalled = false
    private var configurationObserver: NSObjectProtocol?

    func start(_ event: @escaping @MainActor @Sendable (KeyboardAudioInput.Event) -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .mixWithOthers])
        try session.setActive(true)
        do {
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw SottoError("The microphone has no audio input.")
            }
            node.installTap(onBus: 0, bufferSize: KeyboardAudioInput.tapFrameCount, format: format) { @Sendable [input] buffer, time in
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
        try input.begin(id: id, format: format, at: url, bitRate: Configuration.defaultAudioBitRate)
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
