import Foundation
import Combine
import OSLog

/// Each audio file and its metadata are the durable queue. No database or worker service.
@MainActor
public final class NoteLibrary: ObservableObject {
    @Published public private(set) var notes: [RecordingRecord] = []
    @Published public private(set) var transcribingID: String?
    @Published public private(set) var issue: String?
    @Published public private(set) var textRevision = 0
    @Published public private(set) var hasMoreHistory = false
    public let archive: Archive
    private let log = Logger(subsystem: "dev.sotto.notes", category: "queue")
    // Live edits and deletions take precedence over the history snapshot.
    private var historyChanges: Set<String>?
    private var oldestLoadedFile: String?

    public init(archive: Archive) { self.archive = archive }

    /// Visible notes reread their text after local writes or an explicit folder refresh.
    public func invalidateText() { textRevision += 1 }

    public convenience init(directory: URL) throws {
        self.init(archive: try Archive(directory: directory))
        try reload()
    }

    public func reload() throws {
        notes = try Self.readRecords(archive: archive)
        invalidateText()
    }

    /// Refresh the browsed range, including new arrivals, without opening older metadata.
    public func loadHistory(activeRecordingID: String?, pageSize: Int, progress: @escaping @MainActor @Sendable (NoteLoadProgress) -> Void) async throws {
        try await readHistory(more: false, activeRecordingID: activeRecordingID, pageSize: pageSize, progress: progress)
    }

    /// Read the next page after the oldest filename successfully loaded.
    public func loadMoreHistory(activeRecordingID: String?, pageSize: Int, progress: @escaping @MainActor @Sendable (NoteLoadProgress) -> Void) async throws {
        guard oldestLoadedFile != nil else { throw SottoError("Load the newest notes before loading earlier notes.") }
        try await readHistory(more: true, activeRecordingID: activeRecordingID, pageSize: pageSize, progress: progress)
    }

    private func readHistory(more: Bool, activeRecordingID: String?, pageSize: Int, progress: @escaping @MainActor @Sendable (NoteLoadProgress) -> Void) async throws {
        guard pageSize > 0 else { throw SottoError("The note history page size must be positive.") }
        guard historyChanges == nil else { throw SottoError("Note history is already loading.") }
        historyChanges = Set([activeRecordingID, transcribingID].compactMap { $0 })
        defer { historyChanges = nil }
        let archive = archive
        let cursor = oldestLoadedFile
        let task = Task.detached {
            let files = try Self.metadataFiles(archive: archive)
            var ids = Set(files.map { $0.deletingPathExtension().lastPathComponent })
            let page: [URL]
            if let cursor {
                if more {
                    page = Array(files.lazy.filter { $0.lastPathComponent < cursor }.prefix(pageSize))
                } else {
                    let browsed = files.prefix { $0.lastPathComponent >= cursor }.count
                    page = Array(files.prefix(max(pageSize, browsed)))
                }
            } else {
                page = Array(files.prefix(pageSize))
            }
            await progress(.reading(loaded: 0, total: page.count))
            for (index, url) in page.enumerated() {
                try Task.checkCancellation()
                let id = url.deletingPathExtension().lastPathComponent
                let note: RecordingRecord?
                do {
                    note = try Self.readRecord(url)
                } catch {
                    try Task.checkCancellation()
                    if await self.deletedDuringHistoryLoad(id) {
                        note = nil
                    } else if let failure = error as? NoteLoadFailure,
                              (failure.underlying as? CocoaError)?.code == .fileReadNoSuchFile,
                              try Self.metadataFiles(archive: archive).contains(url) == false {
                        // Another device can delete a file between listing and reading it.
                        ids.remove(id)
                        note = nil
                    } else {
                        throw error
                    }
                }
                try Task.checkCancellation()
                await MainActor.run {
                    if let note { self.publishHistory(note) }
                    progress(.reading(loaded: index + 1, total: page.count))
                }
            }
            try Task.checkCancellation()
            let oldest = page.last?.lastPathComponent ?? (more ? cursor : nil)
            let hasMore = oldest.map { oldest in files.contains { $0.lastPathComponent < oldest } } ?? false
            return (ids, oldest, hasMore)
        }
        let (ids, oldest, hasMore) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        notes.removeAll { !ids.contains($0.id) && historyChanges?.contains($0.id) == false }
        oldestLoadedFile = oldest
        hasMoreHistory = hasMore
    }

    private func deletedDuringHistoryLoad(_ id: String) -> Bool {
        historyChanges?.contains(id) == true && !notes.contains { $0.id == id }
    }

    private func publishHistory(_ note: RecordingRecord) {
        guard historyChanges?.contains(note.id) == false else { return }
        var updated = notes.filter { $0.id != note.id }
        let index = updated.firstIndex { $0.startedAt < note.startedAt } ?? updated.endIndex
        updated.insert(note, at: index)
        notes = updated
    }

    /// Recovery is an explicit action after stopping the operation on every device.
    public func recover(_ id: String, activeRecordingID: String?) throws {
        guard let index = notes.firstIndex(where: { $0.id == id }) else {
            throw SottoError("This note is no longer available.")
        }
        guard id != activeRecordingID, id != transcribingID else {
            throw SottoError("Stop this recording or transcription before recovering the note.")
        }
        defer { invalidateText() }
        let url = archive.metadataURL(id)
        var note = try Self.readRecord(url)
        guard note.hasUnfinishedOperation else {
            historyChanges?.insert(id)
            notes[index] = note
            throw SottoError("This note changed elsewhere. Its current status has been loaded; review it before making changes.")
        }
        note.status = note.status == "recording" ? "interrupted" : "failed"
        note.error = "Recovered unfinished operation. Select Transcribe to try again."
        do { try save(note) }
        catch { throw NoteLoadFailure(operation: .recoverNote, url: url, underlying: error) }
    }

    /// Open a library after its first page succeeds.
    public static func open(directory: URL, pageSize: Int, progress: @escaping @MainActor @Sendable (NoteLoadProgress) -> Void) async throws -> NoteLibrary {
        progress(.opening)
        let archive: Archive
        do { archive = try await Task.detached { try Archive(directory: directory) }.value }
        catch { throw NoteLoadFailure(operation: .openFolder, url: directory, underlying: error) }
        let library = NoteLibrary(archive: archive)
        try await library.loadHistory(activeRecordingID: nil, pageSize: pageSize, progress: progress)
        return library
    }

    nonisolated private static func metadataFiles(archive: Archive) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: archive.directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".response.json") }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        } catch { throw NoteLoadFailure(operation: .openFolder, url: archive.directory, underlying: error) }
    }

    nonisolated private static func readRecord(_ url: URL) throws -> RecordingRecord {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let note: RecordingRecord
        do {
            note = try decoder.decode(RecordingRecord.self, from: Data(contentsOf: url))
            let audioExtension = (note.audioFile as NSString).pathExtension
            guard note.id == url.deletingPathExtension().lastPathComponent,
                  Archive.supportedAudioExtensions.contains(audioExtension.lowercased()),
                  note.audioFile == "\(note.id).\(audioExtension)" else { throw SottoError("Invalid note metadata") }
        } catch { throw NoteLoadFailure(operation: .readNote, url: url, underlying: error) }
        return note
    }

    nonisolated private static func loadMissingTitle(for note: inout RecordingRecord, archive: Archive) throws {
        if (note.title == nil || note.title == "") && note.generatedTitle == nil && note.status == "complete" {
            let transcript = archive.transcriptURL(note)
            if FileManager.default.fileExists(atPath: transcript.path) {
                do { note.generatedTitle = RecordingRecord.suggestedTitle(from: try String(contentsOf: transcript, encoding: .utf8)) }
                catch { throw NoteLoadFailure(operation: .readNote, url: transcript, underlying: error) }
            }
        }
    }

    nonisolated private static func readRecords(archive: Archive) throws -> [RecordingRecord] {
        try metadataFiles(archive: archive).map { try readRecord($0) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    public func create(model: String, language: String?) throws -> RecordingRecord {
        let note = try archive.newRecord(model: model, language: language, prompt: "", contextTerms: [])
        historyChanges?.insert(note.id)
        insert(note)
        return note
    }

    private func insert(_ note: RecordingRecord) {
        let index = notes.firstIndex { $0.startedAt < note.startedAt } ?? notes.endIndex
        notes.insert(note, at: index)
    }

    private func writeMetadata(_ note: RecordingRecord) throws {
        try archive.save(note)
        historyChanges?.insert(note.id)
        log.notice("Note \(note.id, privacy: .public): \(note.status, privacy: .public)")
    }

    public func save(_ note: RecordingRecord) throws {
        try writeMetadata(note)
        if let index = notes.firstIndex(where: { $0.id == note.id }) { notes[index] = note }
        else { insert(note) }
    }

    private func queued(_ note: RecordingRecord) throws -> RecordingRecord {
        let size = try Archive.audioByteCount(at: archive.audioURL(note))
        var note = note
        if note.transcribedModel == nil && note.status == "complete" { note.transcribedModel = note.model }
        note.status = "queued"; note.error = nil; note.audioBytes = size
        return note
    }

    public func queue(_ note: RecordingRecord, duration: Double? = nil) throws {
        guard notes.contains(where: { $0.id == note.id }) else {
            throw SottoError("This note is no longer available.")
        }
        let current = try currentNote(matching: note, status: note.status)
        var note = try queued(current)
        if let duration { note.durationSeconds = duration }
        try save(note)
    }

    public func finishRecording(_ note: RecordingRecord, recordingError: String?, stop: () throws -> Double) throws {
        do {
            let duration = try stop()
            if let recordingError { throw SottoError(recordingError) }
            try queue(note, duration: duration)
        } catch {
            try interruptRecording(note, error: error)
            throw error
        }
    }

    public func interruptRecording(_ note: RecordingRecord, error: Error) throws {
        let message = error.localizedDescription
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else {
            throw SottoError("\(message) · The interrupted recording is no longer available.")
        }
        func interrupted(_ source: RecordingRecord) -> RecordingRecord {
            var record = source
            record.status = "interrupted"
            record.error = message
            return record
        }
        var current = notes[index]
        do {
            current = try currentNote(matching: note, status: "recording")
            try save(interrupted(current))
        } catch {
            // A stopped recorder must remain editable even if storage rejects the status write.
            notes[index] = interrupted(current)
            throw SottoError("\(message) · Could not save interrupted status: \(error.localizedDescription)")
        }
    }

    public func transcribe(_ ids: Set<String>, model: String, language: String?) throws {
        // Validate the whole selection before changing its queue state.
        let selected = try editableNotes(ids).map { index, note in
            (index, try queued(note))
        }
        // Publish once, including successful writes if a later one fails.
        var updated = notes
        var changed = false
        defer { if changed { notes = updated } }
        for (index, var note) in selected {
            note.model = model; note.language = language
            try writeMetadata(note)
            updated[index] = note
            changed = true
        }
    }

    private func editableNotes(_ ids: Set<String>) throws -> [(index: Int, note: RecordingRecord)] {
        let cached = notes.enumerated().filter { ids.contains($0.element.id) }
        guard cached.count == ids.count else { throw SottoError("Some selected notes are no longer available.") }
        let selected = try cached.map { index, note in
            (index: index, note: try Self.readRecord(archive.metadataURL(note.id)))
        }
        guard !selected.contains(where: { $0.note.hasUnfinishedOperation || $0.note.id == transcribingID }) else {
            throw SottoError("Wait for active recordings and transcriptions to finish. Recover unfinished notes before changing them.")
        }
        return selected
    }

    private func editableMetadataNote(_ id: String, activeRecordingID: String?) throws -> RecordingRecord {
        guard notes.contains(where: { $0.id == id }) else {
            throw SottoError("This note is no longer available.")
        }
        let note = try Self.readRecord(archive.metadataURL(id))
        guard !note.hasUnfinishedOperation || id == activeRecordingID || id == transcribingID else {
            throw SottoError("Recover this unfinished note before changing it.")
        }
        return note
    }

    private func removeFile(_ url: URL, required: Bool) throws {
        // Unlike recursive removal, unlink cannot delete a directory that replaced a note file.
        guard unlink(url.path) != 0 else { return }
        let code = errno
        if !required && code == ENOENT { return }
        throw SottoError("Could not remove \(url.lastPathComponent): \(String(cString: strerror(code)))")
    }

    public func delete(_ ids: Set<String>) throws {
        let selected = try editableNotes(ids)
        var removed: Set<String> = []
        defer {
            if !removed.isEmpty {
                historyChanges?.formUnion(removed)
                notes.removeAll { removed.contains($0.id) }
            }
        }
        for (_, note) in selected {
            // Metadata goes last so a failed removal remains visible and can be retried.
            for url in [archive.audioURL(note), archive.transcriptURL(note), archive.editedTextURL(note),
                        archive.responseURL(note), archive.metadataURL(note.id)] {
                try removeFile(url, required: false)
            }
            removed.insert(note.id)
        }
    }

    nonisolated public func text(for note: RecordingRecord) throws -> String {
        for url in [archive.editedTextURL(note), archive.transcriptURL(note)] {
            if FileManager.default.fileExists(atPath: url.path) { return try String(contentsOf: url, encoding: .utf8) }
        }
        return ""
    }

    nonisolated public func hasEditedText(for note: RecordingRecord) -> Bool {
        FileManager.default.fileExists(atPath: archive.editedTextURL(note).path)
    }

    nonisolated public func hasMachineTranscript(for note: RecordingRecord) -> Bool {
        FileManager.default.fileExists(atPath: archive.transcriptURL(note).path)
    }

    nonisolated public func machineTranscript(for note: RecordingRecord) throws -> String {
        try String(contentsOf: archive.transcriptURL(note), encoding: .utf8)
    }

    public func useMachineTranscript(for note: RecordingRecord) throws {
        _ = try editableNotes([note.id])
        _ = try machineTranscript(for: note)
        try removeFile(archive.editedTextURL(note), required: true)
        invalidateText()
    }

    public func saveText(_ text: String, for note: RecordingRecord) throws {
        _ = try editableMetadataNote(note.id, activeRecordingID: nil)
        // Keep the machine transcript and raw response when a person edits their note.
        try text.write(to: archive.editedTextURL(note), atomically: true, encoding: .utf8)
        invalidateText()
    }

    public func rename(_ note: RecordingRecord, to title: String, activeRecordingID: String?) throws {
        var note = try editableMetadataNote(note.id, activeRecordingID: activeRecordingID)
        note.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.loadMissingTitle(for: &note, archive: archive)
        try save(note)
    }

    /// A location request may finish after recording stops or the note is deleted locally.
    public func updateLocation(_ location: RecordingLocation?, message: String?, for id: String, activeRecordingID: String?) throws {
        guard notes.contains(where: { $0.id == id }) else { return }
        var note = try editableMetadataNote(id, activeRecordingID: activeRecordingID)
        note.location = location; note.locationStatus = message
        try save(note)
    }

    private func currentNote(matching request: RecordingRecord, status: String) throws -> RecordingRecord {
        let note = try Self.readRecord(archive.metadataURL(request.id))
        guard note.status == status, note.audioFile == request.audioFile,
              note.model == request.model, note.language == request.language,
              note.prompt == request.prompt, note.contextTerms == request.contextTerms else {
            throw SottoError("This note changed elsewhere. Refresh your notes before trying again.")
        }
        return note
    }

    /// Each queued request is attempted once. Failed attempts require explicit selection.
    public func process(ids: Set<String>? = nil, key: () throws -> String,
                        transcribe: (URL, String, RecordingRecord) async throws -> TranscriptionResult) async {
        guard transcribingID == nil else { return }
        issue = nil
        while !Task.isCancelled, let candidate = notes.last(where: { $0.status == "queued" && ids?.contains($0.id) != false }) {
            // Output files can change even if the final metadata write fails.
            defer { transcribingID = nil; invalidateText() }
            var note: RecordingRecord
            do { note = try currentNote(matching: candidate, status: "queued") }
            catch { issue = error.localizedDescription; return }
            do {
                let secret = try key()
                note.status = "transcribing"; note.error = nil
                try save(note)
                transcribingID = note.id
                let result = try await transcribe(archive.audioURL(note), secret, note)
                // Persist a returned result even if cancellation arrived with it.
                do { note = try currentNote(matching: candidate, status: "transcribing") }
                catch {
                    issue = "The transcription could not be saved: \(error.localizedDescription)"
                    return
                }
                try archive.complete(&note, with: result)
            } catch {
                let originalError = error.localizedDescription
                do {
                    note = try currentNote(matching: candidate, status: transcribingID == candidate.id ? "transcribing" : "queued")
                    note.status = "failed"
                    note.error = Task.isCancelled ? "Transcription was cancelled. Retry when ready." : originalError
                    try save(note)
                    if !Task.isCancelled { issue = originalError }
                } catch {
                    issue = "\(originalError) · Could not save transcription status: \(error.localizedDescription)"
                }
                return
            }
            log.notice("Note \(note.id, privacy: .public): complete")
            guard let index = notes.firstIndex(where: { $0.id == note.id }) else {
                issue = "Transcription was saved, but the note list could not refresh: The transcribed recording is no longer in the note list."
                return
            }
            notes[index] = note
        }
    }
}
