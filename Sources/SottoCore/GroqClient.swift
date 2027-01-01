import Foundation

public struct TranscriptionResult: Sendable {
    public let text: String
    public let rawResponse: Data
    public let milliseconds: Int
    public let requestID: String?

    public init(text: String, rawResponse: Data, milliseconds: Int, requestID: String?) {
        self.text = text
        self.rawResponse = rawResponse
        self.milliseconds = milliseconds
        self.requestID = requestID
    }

    func trimmingWhitespace(_ enabled: Bool) -> Self {
        Self(text: enabled ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text,
             rawResponse: rawResponse, milliseconds: milliseconds, requestID: requestID)
    }
}

public struct GroqClient: Sendable {
    static let maximumAttachmentBytes = 25_000_000
    private typealias Response = (text: String, rawResponse: Data, requestID: String?)
    private let transcriptionEndpoint: URL
    private let uploadConfiguration: URLSessionConfiguration
    private let temporaryDirectory: URL
    public init() {
        self.init(transcriptionEndpoint: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
                  uploadConfiguration: .ephemeral, temporaryDirectory: .temporaryDirectory)
    }

    // Internal test seam: production callers always use Groq's HTTPS endpoint.
    init(transcriptionEndpoint: URL, uploadConfiguration: URLSessionConfiguration, temporaryDirectory: URL) {
        self.transcriptionEndpoint = transcriptionEndpoint
        self.temporaryDirectory = temporaryDirectory
        self.uploadConfiguration = uploadConfiguration.copy() as! URLSessionConfiguration
        self.uploadConfiguration.timeoutIntervalForRequest = 120
        self.uploadConfiguration.timeoutIntervalForResource = 180
    }

    /// Authenticated, read-only check. This does not prove inference quota or
    /// microphone/transcription operation; the UI states that distinction.
    public func verifyKey(_ key: String, model: String) async throws {
        guard !key.isEmpty else { throw SottoError("No Groq API key is saved.") }
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw SottoError("Groq returned a non-HTTP response.") }
        try Self.validateKeyResponse(data, statusCode: response.statusCode, model: model)
    }

    static func validateKeyResponse(_ data: Data, statusCode: Int, model: String) throws {
        switch statusCode {
        case 200: break
        case 401: throw SottoError("Key rejected by Groq (HTTP 401). Check the API key and try again.")
        case 403: throw SottoError("Access denied by Groq (HTTP 403). Check project/account permissions.")
        case 429: throw SottoError("Groq rate limit reached (HTTP 429). Try again later; this does not mean the key is invalid.")
        default: throw SottoError("Groq check failed (HTTP \(statusCode)). Key validity could not be confirmed.")
        }
        struct Models: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        let models = try JSONDecoder().decode(Models.self, from: data)
        guard models.data.contains(where: { $0.id == model }) else {
            throw SottoError("Key accepted, but \(model) is not listed by Groq.")
        }
    }

    public func transcribe(file: URL, key: String, record: RecordingRecord, trimWhitespace: Bool) async throws -> TranscriptionResult {
        try await transcribe(file: file, key: key, model: record.model, language: record.language,
                             prompt: record.prompt, trimWhitespace: trimWhitespace)
    }

    public func transcribe(file: URL, key: String, model: String, language: String?, prompt: String,
                           trimWhitespace: Bool) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        let size = try Archive.audioByteCount(at: file)
        guard !key.isEmpty else { throw SottoError("Groq API key is empty.") }

        // All parts share one session; timing covers the complete transcription.
        let session = URLSession(configuration: uploadConfiguration)
        defer { session.invalidateAndCancel() }
        let start = ContinuousClock.now
        let upload = { (audio: URL, context: String) in
            var fields = [("model", model), ("response_format", "verbose_json"), ("temperature", "0")]
            if let language { fields.append(("language", language)) }
            let requestPrompt = prompt.isEmpty ? context : prompt
            if !requestPrompt.isEmpty { fields.append(("prompt", requestPrompt)) }
            return try await transcribeUpload(file: audio, key: key, fields: fields, session: session)
        }
        let response = if size >= Self.maximumAttachmentBytes {
            try await transcribeChunks(file: file, trimWhitespace: trimWhitespace, upload: upload)
        } else {
            try await upload(file, "")
        }
        try Task.checkCancellation()
        let elapsed = start.duration(to: .now).components
        let milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        return TranscriptionResult(text: response.text, rawResponse: response.rawResponse, milliseconds: milliseconds,
                                   requestID: response.requestID).trimmingWhitespace(trimWhitespace)
    }

    private func transcribeChunks(file: URL, trimWhitespace: Bool, upload: (URL, String) async throws -> Response) async throws -> Response {
        let directory = temporaryDirectory.appendingPathComponent("Sotto-chunks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let chunk = directory.appendingPathComponent("chunk.wav")
        let reader = try AudioChunks(file: file)
        var text = ""
        var context = ""
        var completed = 0
        let responseFile = directory.appendingPathComponent("response.json")
        guard FileManager.default.createFile(atPath: responseFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw SottoError("Cannot create temporary transcription response.")
        }
        let output = try FileHandle(forWritingTo: responseFile)
        defer { try? output.close() }
        try output.write(contentsOf: Data("{\"chunks\":[".utf8))
        while let range = try reader.next(to: chunk) {
            do {
                let result = try await upload(chunk, context)
                let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let paragraph = trimWhitespace ? trimmed : result.text
                if !trimmed.isEmpty {
                    if !text.isEmpty { text += "\n\n" }
                    text += paragraph
                }
                context = Self.contextPrompt(trimmed)
                try autoreleasepool {
                    var metadata: [String: Any] = ["start_seconds": range.startSeconds, "duration_seconds": range.durationSeconds]
                    if let requestID = result.requestID { metadata["request_id"] = requestID }
                    if completed > 0 { try output.write(contentsOf: Data(",".utf8)) }
                    let header = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
                    try output.write(contentsOf: header.dropLast())
                    try output.write(contentsOf: Data(",\"response\":".utf8))
                    try output.write(contentsOf: result.rawResponse)
                    try output.write(contentsOf: Data("}".utf8))
                }
                completed += 1
            } catch {
                try Task.checkCancellation()
                throw SottoError("Transcription stopped at part \(completed + 1): \(error.localizedDescription) Original audio is retained at \(file.path). Retrying starts from the beginning.")
            }
            try FileManager.default.removeItem(at: chunk)
        }
        try output.write(contentsOf: Data("],\"text\":".utf8))
        try output.write(contentsOf: JSONEncoder().encode(text))
        try output.write(contentsOf: Data("}".utf8))
        try output.close()
        // The mapping stays valid after unlinking the temporary file. Avoid loading
        // the complete envelope or retaining every decoded word dictionary in RAM.
        let raw = try Data(contentsOf: responseFile, options: .alwaysMapped)
        return (text, raw, nil)
    }

    /// Whisper accepts at most 224 prompt tokens. A 224-byte UTF-8 suffix is a
    /// conservative bound for its byte-level tokenizer, preserving whole characters.
    /// An explicit caller prompt takes precedence over automatic preceding context.
    static func contextPrompt(_ text: String) -> String {
        var bytes = 0
        return String(text.reversed().prefix { character in
            bytes += String(character).utf8.count
            return bytes <= 224
        }.reversed())
    }

    private func transcribeUpload(file: URL, key: String, fields: [(String, String)], session: URLSession) async throws -> Response {
        try Task.checkCancellation()
        guard try Archive.audioByteCount(at: file) < Self.maximumAttachmentBytes else {
            throw SottoError("Audio upload must be below Groq’s 25 MB attachment limit.")
        }
        let boundary = "Sotto-\(UUID().uuidString)"
        // Stream multipart to a temporary file; do not load an entire recording
        // into RAM. Upload file is deleted on success, failure, or cancellation.
        let body = temporaryDirectory.appendingPathComponent("\(boundary).multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        try Self.writeMultipart(audio: file, destination: body, boundary: boundary, fields: fields)
        var request = URLRequest(url: transcriptionEndpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: request, fromFile: body)
        guard let response = response as? HTTPURLResponse else { throw SottoError("Groq returned a non-HTTP response.") }
        guard response.statusCode == 200 else {
            // Include the full key if an echo starts before the cutoff and ends beyond it.
            var count = 2_000
            if let echo = data.prefix(count + key.utf8.count - 1).range(of: Data(key.utf8), options: .backwards) {
                count = max(count, echo.upperBound)
            }
            let detail = String(decoding: data.prefix(count), as: UTF8.self)
                .replacingOccurrences(of: key, with: "[redacted]")
            if response.statusCode == 429 {
                throw SottoError("Groq rate limit reached (HTTP 429). Audio-hour/day quotas apply even to split recordings. Wait for your quota to reset or check your plan at console.groq.com/settings/limits. \(detail)")
            }
            throw SottoError("Groq HTTP \(response.statusCode): \(detail)")
        }
        struct Payload: Decodable { let text: String }
        let decoded = try autoreleasepool { try JSONDecoder().decode(Payload.self, from: data) }
        return (decoded.text, data, response.value(forHTTPHeaderField: "x-request-id"))
    }

    static func writeMultipart(audio: URL, destination: URL, boundary: String, fields: [(String, String)]) throws {
        // Only known extensions belong in the header, never a user-supplied filename.
        let ext = audio.pathExtension.lowercased()
        guard let mime = Archive.audioContentTypes[ext] else { throw SottoError("Unsupported audio extension.") }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw SottoError("Cannot create temporary upload at \(destination.path).")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        func write(_ text: String) throws { try output.write(contentsOf: Data(text.utf8)) }
        for (name, value) in fields {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.\(ext)\"\r\nContent-Type: \(mime)\r\n\r\n")
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        // Release Foundation's temporary buffers after each block, before an
        // entire upload's worth can accumulate on a Swift concurrency thread.
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: 65536), !chunk.isEmpty else { return false }
            try output.write(contentsOf: chunk)
            return true
        }) { }
        try write("\r\n--\(boundary)--\r\n")
    }
}
