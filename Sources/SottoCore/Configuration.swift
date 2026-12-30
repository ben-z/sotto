import Foundation

public struct SottoError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Microphone: Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct Configuration: Codable, Sendable, Equatable {
    public static let defaultModel = "whisper-large-v3-turbo"
    public static let supportedModels = [defaultModel, "whisper-large-v3"]
    public static let defaultLanguage = "en"
    public static let defaultAudioBitRate = 32000
    public static let defaultTrimWhitespace = true
    public static let historyPageSize = 50
    public static let microphoneStartTimeout: Duration = .seconds(10)
    public static let defaultMaxRecordingSeconds: Double = 3 * 60 * 60
    public static let recordingSecondsRange: ClosedRange<Double> = 1...(24 * 60 * 60)

    public static var defaultRecordingsDirectory: String {
        URL.documentsDirectory.appendingPathComponent("Sotto").path
    }

    public var recordingsDirectory: String
    public var model = Self.defaultModel
    public var language: String? = Self.defaultLanguage
    public var trimWhitespace = Self.defaultTrimWhitespace
    public var automaticUpdateChecks = true
    public var paste = true
    public var hotkeyKeyCode: UInt32 = 1 // S
    public var hotkeyModifiers: UInt32 = 4352 // Control + Command (Carbon masks)
    public var hotkeyMode = "hold" // or toggle
    public var maxRecordingSeconds: Double = Self.defaultMaxRecordingSeconds
    public var audioBitRate = Self.defaultAudioBitRate
    public var microphone: Microphone?

    public init(recordingsDirectory: String) { self.recordingsDirectory = recordingsDirectory }

    private enum CodingKeys: String, CodingKey {
        case recordingsDirectory, model, language, paste, hotkeyKeyCode, hotkeyModifiers, hotkeyMode, maxRecordingSeconds, audioBitRate, microphone, trimWhitespace, automaticUpdateChecks
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        recordingsDirectory = try values.decode(String.self, forKey: .recordingsDirectory)
        model = try values.decode(String.self, forKey: .model)
        language = try values.decodeIfPresent(String.self, forKey: .language)
        paste = try values.decode(Bool.self, forKey: .paste)
        hotkeyKeyCode = try values.decode(UInt32.self, forKey: .hotkeyKeyCode)
        hotkeyModifiers = try values.decode(UInt32.self, forKey: .hotkeyModifiers)
        hotkeyMode = try values.decode(String.self, forKey: .hotkeyMode)
        maxRecordingSeconds = try values.decodeIfPresent(Double.self, forKey: .maxRecordingSeconds) ?? Self.defaultMaxRecordingSeconds
        audioBitRate = try values.decode(Int.self, forKey: .audioBitRate)
        microphone = try values.decodeIfPresent(Microphone.self, forKey: .microphone)
        if let enabled = try values.decodeIfPresent(Bool.self, forKey: .automaticUpdateChecks) {
            automaticUpdateChecks = enabled
        }
        trimWhitespace = try values.decodeIfPresent(Bool.self, forKey: .trimWhitespace) ?? Self.defaultTrimWhitespace
    }

    public func validate() throws {
        guard recordingsDirectory.hasPrefix("/") || recordingsDirectory.hasPrefix("~/") else {
            throw SottoError("recordingsDirectory must be an absolute path or start with ~/.")
        }
        guard Self.supportedModels.contains(model) else {
            throw SottoError("Unsupported model: \(model). Use \(Self.supportedModels.joined(separator: " or ")).")
        }
        guard ["toggle", "hold"].contains(hotkeyMode), hotkeyModifiers != 0, hotkeyKeyCode <= 127 else {
            throw SottoError("Invalid hotkey configuration. Use toggle/hold, a key code in 0...127, and nonzero Carbon modifier flags.")
        }
        guard Self.recordingSecondsRange.contains(maxRecordingSeconds) else {
            throw SottoError("Recording limit must be a number between 1 and 86,400 seconds (24 hours).")
        }
        guard (16000...128000).contains(audioBitRate) else {
            throw SottoError("Audio bitrate must be between 16,000 and 128,000.")
        }
        if let microphone, microphone.id.isEmpty || microphone.name.isEmpty {
            throw SottoError("The selected microphone needs a device ID and name.")
        }
        if let language, language.count != 2 || !language.allSatisfy({ $0.isASCII && $0.isLowercase }) {
            throw SottoError("language must be a two-letter lowercase ISO code, or null for detection.")
        }
    }

    public var recordingsURL: URL {
        URL(fileURLWithPath: NSString(string: recordingsDirectory).expandingTildeInPath, isDirectory: true)
    }

    public static func load(from url: URL) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try value.validate()
        return value
    }

    public static func loadOrCreate(from url: URL, recordingsDirectory: String) throws -> Self {
        do { return try load(from: url) }
        catch CocoaError.fileReadNoSuchFile {
            let configuration = Self(recordingsDirectory: recordingsDirectory)
            try configuration.save(to: url)
            return configuration
        }
    }

    public func save(to url: URL) throws {
        try validate()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONFile.write(self, to: url)
    }
}

public enum JSONFile {
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
