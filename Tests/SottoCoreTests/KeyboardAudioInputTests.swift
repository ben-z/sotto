import AVFoundation
import Testing
@testable import SottoCore

@Test(arguments: [8_000, 16_000, 44_100, 48_000, 96_000])
func keyboardRecordsEveryInputChannelAtTheVoiceNoteRate(sampleRate: Int) throws {
    for channels: AVAudioChannelCount in [1, 2] {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: channels))
        let frames = AVAudioFrameCount(sampleRate / 4)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData)
        let input = KeyboardAudioInput()
        let earlier = AVAudioTime(hostTime: 1)
        #expect(input.receive(buffer, at: earlier) == .ready)

        // Put the tone on one channel at a time to catch dropped channels and silent output.
        for active in 0..<Int(channels) {
            for channel in 0..<Int(channels) {
                for i in 0..<Int(frames) {
                    samples[channel][i] = channel == active ? sin(2 * .pi * 440 * Float(i) / Float(sampleRate)) : 0
                }
            }
            let id = UUID()
            let url = URL.temporaryDirectory.appendingPathComponent("\(id).m4a")
            try input.begin(id: id, format: format, at: url, bitRate: Configuration.defaultAudioBitRate)
            #expect(input.receive(buffer, at: earlier) == nil)
            #expect(input.receive(buffer, at: AVAudioTime(hostTime: mach_absolute_time())) == .writing(id))
            #expect(input.receive(buffer, at: AVAudioTime(hostTime: mach_absolute_time())) == nil)
            #expect(try input.finish() == 0.5)

            let saved = try AVAudioFile(forReading: url)
            #expect(saved.processingFormat.channelCount == 1)
            #expect(saved.processingFormat.sampleRate == 16_000)
            let decoded = try #require(AVAudioPCMBuffer(pcmFormat: saved.processingFormat, frameCapacity: 16_000))
            try saved.read(into: decoded)
            #expect(decoded.frameLength == 8_000)
            let data = try #require(decoded.floatChannelData)
            let audio = UnsafeBufferPointer(start: data[0], count: Int(decoded.frameLength))
            #expect(audio.contains { abs($0) > 0.1 })
            try FileManager.default.removeItem(at: url)
        }
    }
}

@Test func keyboardDoesNotSaveAudioFromBeforeRecord() throws {
    let input = KeyboardAudioInput()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: KeyboardAudioInput.tapFrameCount))
    let earlier = AVAudioTime(hostTime: 1)
    #expect(input.receive(buffer, at: earlier) == nil)
    buffer.frameLength = buffer.frameCapacity
    #expect(input.receive(buffer, at: earlier) == .ready)
    let url = URL.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
    try input.begin(id: UUID(), format: format, at: url, bitRate: Configuration.defaultAudioBitRate)
    #expect(input.receive(buffer, at: earlier) == nil)
    #expect(throws: SottoError.self) { try input.finish() }
    try FileManager.default.removeItem(at: url)
}
