#if os(macOS)
import AVFoundation
import Testing
@testable import SottoCore

@Test func microphonePreferenceUsesTheSystemDefaultUntilPinned() throws {
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    var config = Configuration(recordingsDirectory: "/tmp/sotto")
    let legacy = try encoder.encode(config)
    #expect(!String(decoding: legacy, as: UTF8.self).contains("microphone"))
    #expect(try decoder.decode(Configuration.self, from: legacy).microphone == nil)
    config.microphone = Microphone(id: "device-id", name: "Headset")
    #expect(try decoder.decode(Configuration.self, from: encoder.encode(config)) == config)
    config.microphone = Microphone(id: "", name: "Headset")
    #expect(throws: SottoError.self) { try config.validate() }
}

@Test func disconnectedMicrophoneNeverSelectsAnotherDevice() {
    let missing = Microphone(id: UUID().uuidString, name: "Missing headset")
    #expect(throws: SottoError.self) { try Microphone.resolve(missing) }
}

@Test func unsupportedAACRateFailsBeforeOpeningAnAudioFile() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
    #expect(throws: SottoError.self) { try MicrophoneFile(url: url, bitRate: 128000) }
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

private func samples(_ values: [Float], rate: Int, channels: Int, frame: Int) throws -> CMSampleBuffer {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                                           channels: AVAudioChannelCount(channels), interleaved: true))
    let frames = values.count / channels
    let block = try CMBlockBuffer(length: values.count * MemoryLayout<Float>.size)
    try values.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
    let time = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                  presentationTimeStamp: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(rate)),
                                  decodeTimeStamp: .invalid)
    return try CMSampleBuffer(dataBuffer: block, formatDescription: format.formatDescription, numSamples: frames,
                              sampleTimings: [time], sampleSizes: [channels * MemoryLayout<Float>.size])
}

@Test func stoppingDuringDigitalSilenceLeavesNoEmptyAudioFile() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
    let file = try MicrophoneFile(url: url, bitRate: 32000)
    let silent = try samples([0, -0.0, 0, 0], rate: 24000, channels: 1, frame: 0)
    #expect(try !file.append(silent))
    #expect(try await file.finish() == nil)
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test(arguments: [(24000, 1), (48000, 2), (44100, 1), (8000, 1)])
func firstSignalIsRecordedAndLaterPausesArePreserved(rate: Int, channels: Int) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
    let file = try MicrophoneFile(url: url, bitRate: 32000)
    let count = rate / 10
    let silence = [Float](repeating: 0, count: count * channels)
    var tone = silence
    for i in 0..<count { tone[(i + 1) * channels - 1] = 0.5 * sin(2 * .pi * 440 * Float(i) / Float(rate)) }
    #expect(try !file.append(samples(silence, rate: rate, channels: channels, frame: 0)))
    #expect(try file.append(samples(tone, rate: rate, channels: channels, frame: rate)))
    #expect(try !file.append(samples(silence, rate: rate, channels: channels, frame: rate + count)))
    #expect(try !file.append(samples(tone, rate: rate, channels: channels, frame: rate + 2 * count)))
    let duration = try await file.finish()
    defer { try! FileManager.default.removeItem(at: url) }
    #expect(duration == 0.3)
    let input = try AVAudioFile(forReading: url)
    #expect(input.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
    #expect(input.processingFormat.sampleRate == 16000)
    #expect(input.processingFormat.channelCount == 1)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)))
    try input.read(into: buffer)
    let data = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    try #require(data.count == 4800)
    // AAC is lossy, so compare the pause to the tone on either side.
    let first = data[0..<1600].map(abs).reduce(0, +)
    let pause = data[1600..<3200].map(abs).reduce(0, +)
    let last = data[3200...].map(abs).reduce(0, +)
    #expect(min(first, last) > pause * 10)
}

@Test func quietInputAndVeryShortRecordingsKeepTheFirstBuffer() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
    let file = try MicrophoneFile(url: url, bitRate: 32000)
    var quiet = [Float](repeating: 0, count: 480)
    quiet[479] = 0.000001
    #expect(try file.append(samples(quiet, rate: 48000, channels: 1, frame: 0)))
    let duration = try await file.finish()
    defer { try! FileManager.default.removeItem(at: url) }
    #expect(duration == 0.01)
}
#endif
