import Foundation

public struct RecordingRecord: Codable, Sendable, Identifiable {
    public var title: String?
    public var generatedTitle: String?
    public var timeZoneIdentifier: String?
    public var location: RecordingLocation?
    public var locationStatus: String?
    public var transcribedModel: String?
    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return generatedTitle ?? "Voice note"
    }
    static func suggestedTitle(from text: String) -> String? {
        let wordLimit = 9
        let words = text.split(maxSplits: wordLimit, whereSeparator: \.isWhitespace)
        let heading = words.prefix(wordLimit).joined(separator: " ")
        return heading.isEmpty ? nil : String(heading.prefix(80))
    }
    public var id: String
    public var startedAt: Date
    public var status: String
    public var model: String
    public var language: String?
    public var prompt: String
    public var contextTerms: [String]
    public var audioFile: String
    public var durationSeconds: Double?
    public var audioBytes: Int?
    public var requestMilliseconds: Int?
    public var requestID: String?
    public var error: String?
    public var hasUnfinishedOperation: Bool { status == "recording" || status == "transcribing" }

    public init(id: String, model: String, language: String?, prompt: String, contextTerms: [String], audioFile: String) {
        self.id = id; startedAt = Date(); status = "recording"
        timeZoneIdentifier = TimeZone.current.identifier
        self.model = model; self.language = language; self.prompt = prompt
        self.contextTerms = contextTerms; self.audioFile = audioFile
    }
}

public struct RecordingLocation: Codable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var accuracyMeters: Double
    public init(latitude: Double, longitude: Double, accuracyMeters: Double) {
        self.latitude = latitude; self.longitude = longitude; self.accuracyMeters = accuracyMeters
    }
}

public struct Archive: Sendable {
    static let audioContentTypes = [
        "m4a": "audio/mp4", "mp4": "audio/mp4", "mp3": "audio/mpeg", "wav": "audio/wav",
        "flac": "audio/flac", "ogg": "audio/ogg", "webm": "audio/webm"
    ]
    public static let supportedAudioExtensions = Set(audioContentTypes.keys)
    static func audioByteCount(at url: URL) throws -> Int {
        // Successive chunks reuse the same URL. Its cached size or type can describe the previous file.
        var url = url
        url.removeAllCachedResourceValues()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else {
            throw SottoError("Audio must be nonempty and stored in a regular file. Check \(url.lastPathComponent).")
        }
        return bytes
    }

    public let directory: URL

    public init(directory: URL) throws {
        self.directory = directory
        // Never redirect a broken configured destination elsewhere.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let probe = directory.appendingPathComponent(".sotto-write-test-\(UUID().uuidString)")
        try Data().write(to: probe)
        try FileManager.default.removeItem(at: probe)
    }

    func pendingRecord(model: String, language: String?, prompt: String, contextTerms: [String]) -> RecordingRecord {
        let date = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let id = "\(date)-\(UUID().uuidString.lowercased())"
        return RecordingRecord(id: id, model: model, language: language, prompt: prompt, contextTerms: contextTerms, audioFile: "\(id).m4a")
    }

    public func newRecord(model: String, language: String?, prompt: String, contextTerms: [String]) throws -> RecordingRecord {
        let record = pendingRecord(model: model, language: language, prompt: prompt, contextTerms: contextTerms)
        try save(record)
        return record
    }

    func metadataURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }
    func transcriptURL(_ record: RecordingRecord) -> URL { directory.appendingPathComponent("\(record.id).txt") }
    func editedTextURL(_ record: RecordingRecord) -> URL { directory.appendingPathComponent("\(record.id).md") }
    func responseURL(_ record: RecordingRecord) -> URL { directory.appendingPathComponent("\(record.id).response.json") }
    public func audioURL(_ record: RecordingRecord) -> URL { directory.appendingPathComponent(record.audioFile) }

    public func save(_ record: RecordingRecord) throws {
        try JSONFile.write(record, to: metadataURL(record.id))
    }

    public func saveResult(_ result: TranscriptionResult, record: RecordingRecord) throws {
        try result.rawResponse.write(to: responseURL(record), options: .atomic)
        try result.text.write(to: transcriptURL(record), atomically: true, encoding: .utf8)
    }

    /// Persist outputs before marking the attempt complete or delivering text.
    public func complete(_ record: inout RecordingRecord, with result: TranscriptionResult) throws {
        try saveResult(result, record: record)
        var completed = record
        completed.status = "complete"
        completed.error = nil
        completed.transcribedModel = record.model
        completed.generatedTitle = RecordingRecord.suggestedTitle(from: result.text)
        completed.requestMilliseconds = result.milliseconds
        completed.requestID = result.requestID
        try save(completed)
        record = completed
    }
}
