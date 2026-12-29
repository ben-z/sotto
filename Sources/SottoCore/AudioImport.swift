import Foundation

extension Archive {
    /// Preserve the audio itself even when the caller supplied a symbolic link.
    public func importAudio(at input: URL, model: String, language: String?) throws -> RecordingRecord {
        let source = input.resolvingSymlinksInPath()
        let ext = source.pathExtension.lowercased()
        guard Self.supportedAudioExtensions.contains(ext) else { throw SottoError("Unsupported audio extension.") }
        let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard properties.isRegularFile == true, let size = properties.fileSize, size > 0 else {
            throw SottoError("Expected a nonempty audio file at \(source.path).")
        }

        var record = pendingRecord(model: model, language: language, prompt: "", contextTerms: [])
        record.audioFile = "\(record.id).\(ext)"
        record.status = "transcribing"
        let copy = audioURL(record)
        try FileManager.default.copyItem(at: source, to: copy)
        do {
            record.audioBytes = try copy.resourceValues(forKeys: [.fileSizeKey]).fileSize
            try save(record)
            return record
        } catch {
            try FileManager.default.removeItem(at: copy)
            throw error
        }
    }
}
