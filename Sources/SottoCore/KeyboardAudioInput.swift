import AVFoundation

/// The audio callback and the main actor share the writer only under this lock.
/// Finish detaches it before the note library can read the completed AAC file.
public final class KeyboardAudioInput: @unchecked Sendable {
    public static let tapFrameCount: AVAudioFrameCount = 1024

    public enum Event: Sendable, Equatable {
        case ready
        case writing(UUID)
        case failed(String)
    }

    private struct Clip {
        let id: UUID
        let file: AVAudioFile
        let converter: AVAudioConverter
        let converted: AVAudioPCMBuffer
        let start: UInt64
    }

    private let lock = NSLock()
    private var ready = false
    private var clip: Clip?
    private var pending: AVAudioPCMBuffer?
    private var frames: AVAudioFramePosition = 0
    private var failure: Error?

    public init() {}

    public func begin(id: UUID, format: AVAudioFormat, at url: URL, bitRate: Int) throws {
        try lock.withLock {
            if let failure { throw failure }
            guard ready else { throw SottoError("The keyboard microphone is not ready.") }
            guard clip == nil else { throw SottoError("A keyboard recording is already in progress.") }
            // Hardware sample rates and channel counts can be incompatible with the voice note AAC bitrate.
            let file = try AVAudioFile(forWriting: url, settings: Recorder.settings(bitRate: bitRate))
            guard let converter = AVAudioConverter(from: format, to: file.processingFormat),
                  let converted = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: Self.tapFrameCount) else {
                throw SottoError("Cannot convert microphone audio to the voice note format.")
            }
            converter.downmix = true
            frames = 0
            clip = Clip(id: id, file: file, converter: converter, converted: converted, start: mach_absolute_time())
        }
    }

    public func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) -> Event? {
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
                guard buffer.format == clip.converter.inputFormat else { throw SottoError("The microphone format changed.") }
                let first = frames == 0
                try write(buffer, to: clip)
                return first && frames > 0 ? .writing(clip.id) : nil
            } catch {
                failure = error
                return .failed(error.localizedDescription)
            }
        }
    }

    // The converter pulls each tap buffer once. A nil input flushes its remaining samples.
    private func write(_ buffer: AVAudioPCMBuffer?, to clip: Clip) throws {
        pending = buffer
        defer { pending = nil }
        let final = buffer == nil
        var error: NSError?
        while true {
            let status = clip.converter.convert(to: clip.converted, error: &error) { [self] _, state in
                guard let pending else {
                    state.pointee = final ? .endOfStream : .noDataNow
                    return nil
                }
                self.pending = nil
                state.pointee = .haveData
                return pending
            }
            if let error { throw error }
            guard status == .haveData || status == (final ? .endOfStream : .inputRanDry) else {
                throw SottoError("The microphone audio converter stopped unexpectedly.")
            }
            if clip.converted.frameLength > 0 {
                try clip.file.write(from: clip.converted)
                frames += AVAudioFramePosition(clip.converted.frameLength)
            }
            if status != .haveData { return }
        }
    }

    public func finish() throws -> Double {
        try lock.withLock {
            guard let clip else { throw SottoError("There is no keyboard recording to finish.") }
            defer { self.clip = nil }
            if let failure { throw failure }
            try write(nil, to: clip)
            let duration = Double(frames) / clip.file.processingFormat.sampleRate
            guard duration > 0 else { throw SottoError("No microphone audio arrived before recording stopped.") }
            return duration
        }
    }
}
