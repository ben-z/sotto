import AVFoundation

/// One delegate per play attempt. A late callback cannot stop a replacement recording.
@MainActor
public final class NotePlayback: NSObject, AVAudioPlayerDelegate {
    public let id: String
    private let player: AVAudioPlayer
    private var onEnd: ((String?) -> Void)?

    public init(_ note: RecordingRecord, in archive: Archive, onEnd: @escaping (String?) -> Void) throws {
        id = note.id
        player = try AVAudioPlayer(contentsOf: archive.audioURL(note))
        self.onEnd = onEnd
        super.init()
        player.delegate = self
        guard player.play() else { throw SottoError("This recording could not be played.") }
    }

    public func stop() {
        onEnd = nil
        player.delegate = nil
        player.stop()
    }

    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let message = flag ? nil : "Playback stopped unexpectedly. The original audio is retained."
        Task { @MainActor [weak self] in self?.onEnd?(message) }
    }

    nonisolated public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let message = error?.localizedDescription ?? "This recording could not be decoded."
        Task { @MainActor [weak self] in self?.onEnd?(message) }
    }
}
