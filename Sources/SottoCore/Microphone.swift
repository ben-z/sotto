#if os(macOS)
import AVFoundation

extension Microphone {
    private init(_ device: AVCaptureDevice) {
        self.init(id: device.uniqueID, name: device.localizedName)
    }

    public static var available: [Self] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map(Self.init)
    }

    public static var systemDefault: Self? {
        AVCaptureDevice.default(for: .audio).map(Self.init)
    }

    static func resolve(_ choice: Self?) throws -> AVCaptureDevice {
        if let choice {
            guard let device = AVCaptureDevice(uniqueID: choice.id), device.isConnected, device.hasMediaType(.audio) else {
                throw SottoError("Reconnect \(choice.name) or choose another microphone in Sotto Settings.")
            }
            return device
        }
        guard let device = AVCaptureDevice.default(for: .audio) else {
            throw SottoError("No microphone is available. Connect one and check Sound → Input in System Settings.")
        }
        return device
    }
}
#endif
