#if os(macOS)
import AVFoundation

/// AVFoundation starts some Bluetooth inputs with buffers of digital silence.
/// Keep the entire first buffer with a signal, then keep every buffer, including pauses.
final class MicrophoneFile {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput

    init(url: URL, bitRate: Int) throws {
        let settings = Recorder.settings(bitRate: bitRate)
        // AVAssetWriter can accept an unsupported AAC bit rate at setup and
        // leave an empty file when the first buffer arrives.
        guard let aac = AVAudioFormat(settings: settings),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: aac.sampleRate, channels: aac.channelCount),
              let maximum = AVAudioConverter(from: pcm, to: aac)?.applicableEncodeBitRates?.map(\.intValue).max() else {
            throw SottoError("Cannot determine the available AAC recording bit rates.")
        }
        guard bitRate <= maximum else {
            throw SottoError("The AAC encoder supports up to \(maximum) bits per second. Lower audioBitRate in Sotto’s configuration file.")
        }
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw SottoError("Cannot encode microphone audio as AAC.") }
        writer.add(input)
    }

    /// Returns true once, after the encoder accepts the first buffer with a signal.
    func append(_ samples: CMSampleBuffer) throws -> Bool {
        guard samples.isValid, samples.dataReadiness == .ready else {
            throw SottoError("The microphone delivered invalid audio.")
        }
        guard samples.numSamples > 0 else { return false }
        let starting = writer.status == .unknown
        if starting {
            guard try Self.hasSignal(samples) else { return false }
            guard writer.startWriting() else { throw writer.error ?? SottoError("Could not start writing the recording.") }
            writer.startSession(atSourceTime: samples.presentationTimeStamp)
        }
        guard input.isReadyForMoreMediaData, input.append(samples) else {
            throw writer.error ?? SottoError("Could not keep up with the microphone. Check the recording folder and free space.")
        }
        return starting
    }

    private static func hasSignal(_ samples: CMSampleBuffer) throws -> Bool {
        guard let format = samples.formatDescription?.audioStreamBasicDescription, format.mFormatID == kAudioFormatLinearPCM else {
            throw SottoError("Expected uncompressed microphone audio.")
        }
        return try samples.withAudioBufferList(flags: .audioBufferListAssure16ByteAlignment) { buffers, _ in
            buffers.contains { buffer in
                let bytes = UnsafeRawBufferPointer(start: buffer.mData, count: Int(buffer.mDataByteSize))
                if format.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
                    // Both signs of floating-point zero represent silence.
                    if format.mBitsPerChannel == 64 { return bytes.bindMemory(to: Double.self).contains { $0 != 0 } }
                    return bytes.bindMemory(to: Float.self).contains { $0 != 0 }
                }
                return bytes.contains { $0 != 0 }
            }
        }
    }

    func finish() async throws -> Double? {
        guard writer.status != .unknown else { return nil }
        if writer.status == .writing {
            input.markAsFinished()
            await writer.finishWriting()
        }
        guard writer.status == .completed else { throw writer.error ?? SottoError("Could not finish the recording.") }
        let file = try AVAudioFile(forReading: writer.outputURL)
        return Double(file.length) / file.processingFormat.sampleRate
    }
}

/// One instance per recording. The serial queue owns the session and the file
/// until capture has stopped and the file can be finalized without further writes.
final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.sotto.microphone", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var file: MicrophoneFile?
    private var failure: Error?
    private let onReady: @MainActor @Sendable () -> Void
    private let onFailure: @MainActor @Sendable (String) -> Void

    init(onReady: @escaping @MainActor @Sendable () -> Void, onFailure: @escaping @MainActor @Sendable (String) -> Void) {
        self.onReady = onReady
        self.onFailure = onFailure
    }

    func start(at url: URL, bitRate: Int, microphone: Microphone?,
               onSelected: @escaping @MainActor @Sendable (String) -> Void) {
        queue.async { [self] in
            do {
                let device = try Microphone.resolve(microphone)
                // Opening a Bluetooth device can block. Queue its name first, on the
                // same queue as the ready event, to preserve their order.
                let name = device.localizedName
                DispatchQueue.main.async { onSelected(name) }
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput()
                let session = AVCaptureSession()
                guard session.canAddInput(input) else { throw SottoError("Cannot use \(device.localizedName) for recording.") }
                session.addInput(input)
                guard session.canAddOutput(output) else { throw SottoError("Cannot receive audio from the microphone.") }
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: queue)
                file = try MicrophoneFile(url: url, bitRate: bitRate)
                self.session = session
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(interrupted), name: AVCaptureDevice.wasDisconnectedNotification, object: device)
                for notification in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                                     AVCaptureSession.didStopRunningNotification] {
                    center.addObserver(self, selector: #selector(interrupted), name: notification, object: session)
                }
                session.startRunning()
            } catch { fail(error) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput samples: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard session != nil, failure == nil, let file else { return }
        do {
            if try file.append(samples) {
                DispatchQueue.main.async { [self] in onReady() }
            }
        } catch { fail(error) }
    }

    @objc private func interrupted(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
        queue.async { [self] in
            guard session != nil else { return }
            fail(error ?? SottoError("Microphone disconnected or recording was interrupted."))
        }
    }

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        Task { @MainActor in onFailure(error.localizedDescription) }
    }

    func stop() async throws -> Double? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                NotificationCenter.default.removeObserver(self)
                session?.stopRunning()
                session = nil
                continuation.resume()
            }
        }
        let duration = try await file?.finish()
        if let failure { throw failure }
        return duration
    }
}
#endif
