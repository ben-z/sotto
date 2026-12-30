import Combine
import Foundation
import Testing
@testable import SottoCore

@MainActor
private func queuedNote(_ library: NoteLibrary) throws -> RecordingRecord {
    let note = try library.create(model: "whisper-large-v3-turbo", language: "en")
    try Data([1, 2, 3]).write(to: library.archive.audioURL(note))
    try library.queue(note, duration: 2)
    return note
}

@MainActor @Test func creatingRecordingDoesNotRereadExistingNotes() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let first = try library.create(model: "whisper-large-v3-turbo", language: "en")
    let metadata = directory.appendingPathComponent("\(first.id).json")
    try FileManager.default.removeItem(at: metadata)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
    let second = try library.create(model: "whisper-large-v3", language: nil)
    #expect(library.notes.map(\.id) == [second.id, first.id])
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    let saved = try decoder.decode(RecordingRecord.self, from: Data(contentsOf: directory.appendingPathComponent("\(second.id).json")))
    #expect(saved.id == second.id)
    #expect(saved.status == "recording")
}

@MainActor @Test func unfinishedOperationsRequireExplicitRecoveryAfterRelaunch() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    var queued = try queuedNote(library)
    queued.status = "transcribing"; try library.save(queued)
    let interrupted = try library.create(model: "whisper-large-v3", language: nil)
    let restored = try NoteLibrary(directory: directory)
    #expect(restored.notes.first { $0.id == queued.id }?.status == "transcribing")
    #expect(restored.notes.first { $0.id == interrupted.id }?.status == "recording")
    for note in [queued, interrupted] {
        #expect(throws: SottoError.self) { try restored.delete([note.id]) }
        #expect(throws: SottoError.self) { try restored.transcribe([note.id], model: "fixture", language: nil) }
        #expect(throws: SottoError.self) { try restored.rename(note, to: "Changed", activeRecordingID: nil) }
        #expect(throws: SottoError.self) { try restored.saveText("Changed", for: note) }
        try restored.recover(note.id, activeRecordingID: nil)
    }
    #expect(restored.notes.first { $0.id == queued.id }?.status == "failed")
    #expect(restored.notes.first { $0.id == interrupted.id }?.status == "interrupted")
    #expect(try Data(contentsOf: restored.archive.audioURL(queued)) == Data([1, 2, 3]))
}

@MainActor @Test func networkFailureRequiresExplicitRetry() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    var calls = 0
    await library.process(key: { "fixture" }) { _, _, _ in
        calls += 1
        throw URLError(.networkConnectionLost)
    }
    #expect(library.notes.first?.status == "failed")
    #expect(library.issue != nil)
    let restored = try NoteLibrary(directory: directory)
    await restored.process(key: { "fixture" }) { _, _, _ in
        calls += 1
        throw SottoError("Unexpected retry")
    }
    #expect(calls == 1)
    try restored.transcribe([note.id], model: note.model, language: note.language)
    await restored.process(key: { "fixture" }) { _, _, _ in
        calls += 1
        return TranscriptionResult(text: "Recovered", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    #expect(calls == 2)
    #expect(restored.notes.first?.status == "complete")
    #expect(try Data(contentsOf: library.archive.audioURL(note)) == Data([1, 2, 3]))
}

@MainActor @Test func queueIncludesNewNotesAndPreservesEditsDuringUpload() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let first = try queuedNote(library)
    var uploaded: [String] = []
    await library.process(key: { "fixture" }) { _, _, note in
        uploaded.append(note.id)
        if note.id == first.id {
            _ = try queuedNote(library)
            try library.rename(note, to: "Ideas", activeRecordingID: nil)
            try library.saveText("My edited note", for: note)
        }
        return TranscriptionResult(text: "Original transcript", rawResponse: Data("{}".utf8), milliseconds: 10, requestID: nil)
    }
    #expect(uploaded.count == 2)
    #expect(Set(uploaded).count == 2)
    #expect(library.notes.allSatisfy { $0.status == "complete" })
    #expect(library.notes.first { $0.id == first.id }?.title == "Ideas")
    #expect(try library.text(for: first) == "My edited note")
    #expect(try String(contentsOf: directory.appendingPathComponent("\(first.id).txt"), encoding: .utf8) == "Original transcript")
}

@MainActor @Test func failedUploadRequiresExplicitRetry() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    _ = try queuedNote(library)
    await library.process(key: { "fixture" }) { _, _, _ in throw SottoError("Key rejected") }
    #expect(library.notes.first?.status == "failed")
    await library.process(key: { "fixture" }) { _, _, _ in
        Issue.record("Failed requests must not loop")
        throw SottoError("Unexpected retry")
    }
    try library.queue(#require(library.notes.first))
    #expect(library.notes.first?.status == "queued")
}

@MainActor @Test func reentrantProcessingDoesNotUploadTwice() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    _ = try queuedNote(library)
    var calls = 0
    await library.process(key: { "fixture" }) { _, _, _ in
        calls += 1
        await library.process(key: { "fixture" }) { _, _, _ in
            Issue.record("Only one upload may run")
            throw SottoError("Duplicate upload")
        }
        return TranscriptionResult(text: "Done", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    #expect(calls == 1)
    #expect(library.transcribingID == nil)
}

@MainActor @Test func finishingRecordingPreservesTitleEdits() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let recording = try library.create(model: "whisper-large-v3-turbo", language: "en")
    try Data([1, 2, 3]).write(to: library.archive.audioURL(recording))
    try library.rename(recording, to: "A thought while recording", activeRecordingID: recording.id)
    try library.queue(recording, duration: 5)
    #expect(library.notes.first?.title == "A thought while recording")
    #expect(library.notes.first?.durationSeconds == 5)
}

@MainActor @Test func cancelledUploadRequiresExplicitRetry() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    _ = try queuedNote(library)
    let (started, signal) = AsyncStream<Void>.makeStream()
    let task = Task {
        await library.process(key: { "fixture" }) { _, _, _ in
            signal.yield(()); signal.finish()
            try await Task.sleep(for: .seconds(60))
            throw SottoError("Cancellation did not reach the upload")
        }
    }
    for await _ in started { break }
    task.cancel()
    await task.value
    #expect(library.notes.first?.status == "failed")
    #expect(library.notes.first?.error != nil)
    #expect(library.transcribingID == nil)
    #expect(try NoteLibrary(directory: directory).notes.first?.status == "failed")
}

@MainActor @Test func unreadableMetadataIdentifiesTheFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("{".utf8).write(to: directory.appendingPathComponent("broken.json"))
    do {
        _ = try NoteLibrary(directory: directory)
        Issue.record("Corrupt metadata must be reported")
    } catch { #expect(error.localizedDescription.contains("broken.json")) }
}

@MainActor @Test func completedResponseSurvivesLateCancellation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    let task = Task {
        await library.process(key: { "fixture" }) { _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return TranscriptionResult(text: "Already received", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
        }
    }
    await task.value
    #expect(library.notes.first?.status == "complete")
    #expect(try library.text(for: note) == "Already received")
    #expect(library.issue == nil)
}

@MainActor @Test func retranscriptionKeepsEditsAndTracksCompletedModel() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    await library.process(key: { "fixture" }) { _, _, _ in
        TranscriptionResult(text: "Planning the next garden project", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    #expect(library.notes[0].displayTitle == "Planning the next garden project")
    try library.rename(note, to: "Garden", activeRecordingID: nil)
    try library.saveText("My own notes", for: note)
    try library.transcribe([note.id], model: "whisper-large-v3", language: nil)
    #expect(library.notes[0].transcribedModel == "whisper-large-v3-turbo")
    await library.process(key: { "fixture" }) { _, _, request in
        #expect(request.model == "whisper-large-v3")
        #expect(request.language == nil)
        return TranscriptionResult(text: "A better transcript", rawResponse: Data("{}".utf8), milliseconds: 2, requestID: nil)
    }
    let restored = try NoteLibrary(directory: directory)
    #expect(restored.notes[0].displayTitle == "Garden")
    #expect(restored.notes[0].transcribedModel == "whisper-large-v3")
    #expect(try restored.text(for: note) == "My own notes")
    try restored.rename(note, to: " ", activeRecordingID: nil)
    #expect(restored.notes[0].displayTitle == "A better transcript")
    #expect(try String(contentsOf: directory.appendingPathComponent("\(note.id).txt"), encoding: .utf8) == "A better transcript")
}

@MainActor @Test func batchDeletionRemovesOnlySelectedNotesAndProtectsActiveWork() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let first = try queuedNote(library)
    let second = try queuedNote(library)
    let active = try library.create(model: "fixture", language: "en")
    #expect(throws: (any Error).self) { try library.delete([first.id, active.id]) }
    #expect(FileManager.default.fileExists(atPath: library.archive.audioURL(first).path))
    try library.saveText("Edited", for: first)
    await library.process(key: { "fixture" }) { _, _, note in
        #expect(throws: (any Error).self) { try library.delete([note.id]) }
        return TranscriptionResult(text: "Transcript", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    try library.delete([first.id, second.id])
    #expect(library.notes.map(\.id) == [active.id])
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["\(active.id).json"])
}

@MainActor @Test func staleQueueRequestDoesNotRecreateARemovedNote() throws {
    let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    // Sync can remove metadata before removing the corresponding audio.
    let metadata = library.archive.metadataURL(note.id)
    try FileManager.default.removeItem(at: metadata)
    try library.reload()
    #expect(throws: SottoError.self) { try library.queue(note) }
    #expect(library.notes.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: metadata.path))
    #expect(try Data(contentsOf: library.archive.audioURL(note)) == Data([1, 2, 3]))
}

@MainActor @Test func batchTranscriptionAndDeletionPublishOneListChangeEach() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let first = try queuedNote(library)
    let unchanged = try queuedNote(library)
    let last = try queuedNote(library)
    let ids: Set<String> = [first.id, last.id]
    var updates: [[String]] = []
    let observation = library.$notes.dropFirst().sink { updates.append($0.map(\.model)) }
    defer { observation.cancel() }

    try library.transcribe(ids, model: "new", language: nil)
    try library.delete(ids)

    #expect(updates == [["new", unchanged.model, "new"], [unchanged.model]])
    #expect(library.notes.map(\.id) == [unchanged.id])
}

@MainActor @Test func batchFailurePublishesOnlyTheChangesSavedToDisk() throws {
    for deleting in [false, true] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try! FileManager.default.removeItem(at: directory) }
        let library = try NoteLibrary(directory: directory)
        let blocked = try queuedNote(library)
        let newer = try queuedNote(library)
        let ids: Set<String> = [newer.id, blocked.id]
        // The second file must pass validation and fail only when written or removed.
        let path = directory.appendingPathComponent("\(blocked.id).json").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
        defer { try! FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path) }

        #expect(throws: (any Error).self) {
            if deleting { try library.delete(ids) }
            else { try library.transcribe(ids, model: "new", language: nil) }
        }

        for notes in [library.notes, try NoteLibrary(directory: directory).notes] {
            #expect(notes.first { $0.id == blocked.id }?.model == blocked.model)
            #expect(notes.first { $0.id == newer.id }?.model == (deleting ? nil : "new"))
        }
    }
}

@MainActor @Test(arguments: ["m4a", "md"])
func removingNoteFilesNeverDeletesAFolder(_ fileExtension: String) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    let folder = directory.appendingPathComponent("\(note.id).\(fileExtension)")
    if fileExtension == "m4a" { try FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let unrelated = folder.appendingPathComponent("keep.txt")
    try Data("Unrelated".utf8).write(to: unrelated)

    if fileExtension == "md" {
        try "Transcript".write(to: library.archive.transcriptURL(note), atomically: true, encoding: .utf8)
        #expect(throws: SottoError.self) { try library.useMachineTranscript(for: note) }
    }
    #expect(throws: SottoError.self) { try library.delete([note.id]) }
    #expect(try Data(contentsOf: unrelated) == Data("Unrelated".utf8))
    #expect(try NoteLibrary(directory: directory).notes.first?.model == note.model)
}

@MainActor @Test func transcriptionRequiresTheSelectedAudioFile() throws {
    let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try! FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    let other = try queuedNote(library)
    let audio = library.archive.audioURL(note)
    try FileManager.default.removeItem(at: audio)
    try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: library.archive.audioURL(other))
    #expect(throws: SottoError.self) { try library.transcribe([note.id, other.id], model: "new", language: nil) }
    try FileManager.default.removeItem(at: audio)
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: false)
    try Data([1]).write(to: audio.appendingPathComponent("unrelated"))
    #expect(throws: SottoError.self) { try library.transcribe([note.id, other.id], model: "new", language: nil) }
    #expect(try NoteLibrary(directory: directory).notes.allSatisfy { $0.model == note.model })
}

@MainActor @Test func batchTranscriptionValidatesWholeSelectionBeforeQueueing() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    var first = try queuedNote(library)
    first.status = "complete"; try library.save(first)
    let active = try library.create(model: "fixture", language: nil)
    #expect(throws: (any Error).self) { try library.transcribe([first.id, active.id], model: "new", language: nil) }
    #expect(library.notes.first { $0.id == first.id }?.status == "complete")
    #expect(library.notes.first { $0.id == first.id }?.model == first.model)
}

@MainActor @Test func recordingPlaceAndTimeZoneSurviveRelaunch() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    var note = try queuedNote(library)
    note.timeZoneIdentifier = "America/Los_Angeles"
    note.location = RecordingLocation(latitude: 37.3, longitude: -122.1, accuracyMeters: 100)
    try library.save(note)
    let restored = try NoteLibrary(directory: directory).notes[0]
    #expect(restored.timeZoneIdentifier == "America/Los_Angeles")
    #expect(restored.location?.latitude == 37.3)
    #expect(restored.location?.accuracyMeters == 100)
}

@MainActor @Test func encoderFailureRetainsAudioWithoutUploading() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try library.create(model: "fixture", language: "en")
    try Data([1, 2, 3]).write(to: library.archive.audioURL(note))
    var stopped = false
    #expect(throws: (any Error).self) {
        try library.finishRecording(note, recordingError: "Encoder failed") { stopped = true; return 2 }
    }
    #expect(stopped)
    #expect(library.notes[0].status == "interrupted")
    #expect(library.notes[0].error == "Encoder failed")
    #expect(try NoteLibrary(directory: directory).notes[0].status == "interrupted")
    #expect(try Data(contentsOf: library.archive.audioURL(note)) == Data([1, 2, 3]))
    await library.process(key: { "fixture" }) { _, _, _ in
        Issue.record("An encoder failure must not trigger an upload")
        throw SottoError("Unexpected upload")
    }
    try library.delete([note.id])
    #expect(library.notes.isEmpty)
}

@MainActor @Test func stopFailureCanBeRetriedWithoutRelaunch() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try library.create(model: "fixture", language: "en")
    try Data([1, 2, 3]).write(to: library.archive.audioURL(note))
    #expect(throws: (any Error).self) {
        try library.finishRecording(note, recordingError: nil) { throw SottoError("Audio session could not deactivate") }
    }
    #expect(library.notes[0].status == "interrupted")
    try library.transcribe([note.id], model: "fixture", language: "en")
    #expect(library.notes[0].status == "queued")
}

@MainActor @Test func finalizationWriteFailureRetainsAudioWithoutRecreatingMissingMetadata() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try library.create(model: "fixture", language: "en")
    try Data([1, 2, 3]).write(to: library.archive.audioURL(note))
    let metadata = directory.appendingPathComponent("\(note.id).json")
    try FileManager.default.removeItem(at: metadata)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
    do {
        try library.finishRecording(note, recordingError: nil) { 2 }
        Issue.record("The failed metadata write must be reported")
    } catch { #expect(error.localizedDescription.contains("Could not save interrupted status")) }
    #expect(library.notes[0].status == "interrupted")
    try FileManager.default.removeItem(at: metadata)
    #expect(throws: NoteLoadFailure.self) { try library.transcribe([note.id], model: "fixture", language: "en") }
    #expect(!FileManager.default.fileExists(atPath: metadata.path))
    #expect(library.notes[0].status == "interrupted")
    #expect(try Data(contentsOf: library.archive.audioURL(note)) == Data([1, 2, 3]))
    try library.archive.save(library.notes[0])
    try library.transcribe([note.id], model: "fixture", language: "en")
    #expect(try NoteLibrary(directory: directory).notes[0].status == "queued")
}

@MainActor @Test func explicitSelectionLeavesOtherSavedAudioUntouched() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let first = try queuedNote(library)
    let second = try queuedNote(library)
    await library.process(ids: [second.id], key: { "fixture" }) { _, _, note in
        #expect(note.id == second.id)
        return TranscriptionResult(text: "Selected", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    #expect(library.notes.first { $0.id == first.id }?.status == "queued")
    #expect(library.notes.first { $0.id == second.id }?.status == "complete")
}

@MainActor @Test func explicitRecoveryRejectsActiveRecordingAndSessionUpload() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    var active = try library.create(model: "whisper-large-v3", language: "en")
    for status in ["recording", "transcribing"] {
        active.status = status
        try library.save(active)
        let metadata = directory.appendingPathComponent("\(active.id).json")
        let original = try Data(contentsOf: metadata)
        #expect(throws: SottoError.self) { try library.recover(active.id, activeRecordingID: active.id) }
        #expect(library.notes.first?.status == status)
        #expect(try Data(contentsOf: metadata) == original)
    }
}

@MainActor @Test func asynchronousHistoryReadsExistingArchive() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try NoteLibrary(directory: directory)
    let note = try queuedNote(source)
    let history = NoteLibrary(archive: source.archive)
    #expect(history.notes.isEmpty)
    try await history.loadHistory(activeRecordingID: nil, pageSize: Configuration.historyPageSize) { _ in }
    #expect(history.notes.map(\.id) == [note.id])
    #expect(history.notes.first?.status == "queued")
}

@MainActor @Test func replacingEditedNoteRestoresMachineTranscriptUpdates() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    try library.rename(note, to: "My title", activeRecordingID: nil)
    try library.saveText("My edits", for: note)
    let audio = try Data(contentsOf: library.archive.audioURL(note))
    await library.process(ids: [note.id], key: { "fixture" }) { _, _, _ in
        TranscriptionResult(text: "New machine output", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    #expect(try library.text(for: note) == "My edits")
    #expect(try library.machineTranscript(for: note) == "New machine output")
    try library.useMachineTranscript(for: note)
    #expect(!library.hasEditedText(for: note))
    #expect(try library.text(for: note) == "New machine output")
    #expect(library.notes.first?.title == "My title")
    #expect(try Data(contentsOf: library.archive.audioURL(note)) == audio)
    try library.transcribe([note.id], model: "whisper-large-v3", language: "en")
    await library.process(ids: [note.id], key: { "fixture" }) { _, _, _ in
        TranscriptionResult(text: "Next machine output", rawResponse: Data("{}".utf8), milliseconds: 1, requestID: nil)
    }
    #expect(try library.text(for: note) == "Next machine output")
}

@MainActor @Test func missingMachineTranscriptDoesNotEraseEditedNote() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = try NoteLibrary(directory: directory)
    let note = try queuedNote(library)
    try library.saveText("Only copy of my edits", for: note)
    #expect(throws: (any Error).self) { try library.useMachineTranscript(for: note) }
    #expect(try library.text(for: note) == "Only copy of my edits")
}
