import AVFoundation
import Combine
import CoreLocation
import OSLog
import SottoCore
import UIKit

@MainActor
final class NotesStore: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = NotesStore()
    enum LibraryState {
        case idle
        case loading(NoteLoadProgress)
        case failed(NoteLoadFailure, progress: NoteLoadProgress)
        case ready
    }
    @Published private(set) var libraryState: LibraryState = .idle
    @Published private(set) var library: NoteLibrary?
    var openingLibrary: Bool {
        if case .loading = libraryState { return true }
        return false
    }
    private var openingTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private enum HistoryRequest { case initial, refresh, older }
    private var failedHistoryRequest: HistoryRequest?
    private var needsHistoryRefresh = false
    var editingNote = false {
        didSet {
            if !editingNote && needsHistoryRefresh && historyTask == nil {
                needsHistoryRefresh = false
                Task { await loadLibrary() }
            }
        }
    }
    private var selectedFolder: URL?
    private var folder: NotesFolder?
    @Published private(set) var recording: RecordingRecord?
    @Published private(set) var preparing = false
    @Published private(set) var keyboard: KeyboardSession?
    var activeRecordingID: String? { recording?.id ?? keyboard?.note?.id }
    var isRecordingOrPreparing: Bool { preparing || recording != nil || keyboard != nil }
    var canStartKeyboard: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if KeyboardSession.usesFixture { return true }
        #endif
        return keyStored
    }
    @Published var error: String?
    @Published private var playback: NotePlayback?
    var playingID: String? { playback?.id }
    @Published private(set) var keyStored = false
    @Published var locationEnabled = UserDefaults.standard.bool(forKey: "notes.location") {
        didSet {
            UserDefaults.standard.set(locationEnabled, forKey: "notes.location")
            if locationEnabled { locationManager.requestWhenInUseAuthorization() }
            else {
                for request in locationRequests.values { request.manager.delegate = nil; request.manager.stopUpdatingLocation() }
                locationRequests.removeAll(); locationMessage = nil
            }
        }
    }
    @Published private(set) var locationMessage: String?
    private lazy var locationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        return manager
    }()
    private var locationRequests: [ObjectIdentifier: (manager: CLLocationManager, noteID: String)] = [:]
    private let recorder = Recorder()
    private let log = Logger(subsystem: "dev.sotto.notes", category: "audio")
    private var worker: Task<Void, Never>?
    private var pendingTranscriptions: Set<String> = []
    private var deadline: Task<Void, Never>?
    private let bookmarkURL = URL.applicationSupportDirectory.appendingPathComponent("Sotto/folder.bookmark")
    var model: String { UserDefaults.standard.string(forKey: "notes.model") ?? Configuration.defaultModel }
    var maxRecordingSeconds: Double {
        let saved = UserDefaults.standard.double(forKey: "notes.maxRecordingSeconds")
        return Configuration.recordingSecondsRange.contains(saved) ? saved : Configuration.defaultMaxRecordingSeconds
    }
    var language: String? {
        let value = UserDefaults.standard.string(forKey: "notes.language") ?? Configuration.defaultLanguage
        return value.isEmpty ? nil : value
    }

    override init() {
        super.init()
        refreshKey()
        do { try DictationChannel().clear() }
        catch { self.error = error.localizedDescription }
        NotificationCenter.default.addObserver(self, selector: #selector(deviceLocking), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        recorder.onUnexpectedStop = { [weak self] message in
            self?.finish(recordingError: message)
        }
    }

    func openLibraryIfNeeded() async {
        if case .idle = libraryState { await loadLibrary() }
        else if let openingTask { await openingTask.value }
    }

    func loadLibrary() async {
        if library == nil { await startOpening().value }
        else if editingNote { needsHistoryRefresh = true }
        else { await startHistoryLoading(.refresh).value }
    }

    func refreshAfterForegrounding() async {
        guard library != nil, openingTask == nil else { return }
        await loadLibrary()
    }

    func loadMoreHistory() async {
        guard !editingNote, historyTask == nil, library?.hasMoreHistory == true,
              case .ready = libraryState else { return }
        await startHistoryLoading(.older).value
    }

    func retryHistory() async {
        guard !editingNote, let failedHistoryRequest else { return }
        await startHistoryLoading(failedHistoryRequest).value
    }

    private func startOpening() -> Task<Void, Never> {
        if let openingTask { return openingTask }
        libraryState = .loading(.opening)
        log.notice("Opening notes")
        let selectedFolder = selectedFolder
        let bookmarkURL = bookmarkURL
        let task = Task {
            defer { openingTask = nil }
            do {
                let destination = try await Task.detached {
                    try NotesFolder(selected: selectedFolder, bookmarkURL: bookmarkURL)
                }.value
                let archive: Archive
                do { archive = try await Task.detached { try Archive(directory: destination.url) }.value }
                catch { throw NoteLoadFailure(operation: .openFolder, url: destination.url, underlying: error) }
                if selectedFolder != nil {
                    try await Task.detached { try destination.saveBookmark(to: bookmarkURL) }.value
                }
                folder = destination
                library = NoteLibrary(archive: archive)
                _ = startHistoryLoading(.initial)
            } catch {
                let failure: NoteLoadFailure
                if let reported = error as? NoteLoadFailure { failure = reported }
                else { failure = NoteLoadFailure(operation: .openFolder, url: bookmarkURL, underlying: error) }
                log.error("Opening notes failed: \(failure.technicalDetails, privacy: .public)")
                libraryState = .failed(failure, progress: .opening)
            }
        }
        openingTask = task
        return task
    }

    private func startHistoryLoading(_ request: HistoryRequest) -> Task<Void, Never> {
        if let historyTask {
            if request == .refresh { needsHistoryRefresh = true }
            return historyTask
        }
        guard let library else { preconditionFailure("Open the notes folder before loading history.") }
        libraryState = .loading(.reading(loaded: 0, total: 0))
        let task = Task {
            defer { historyTask = nil }
            var request = request
            while true {
                libraryState = .loading(.reading(loaded: 0, total: 0))
                var progress = NoteLoadProgress.reading(loaded: 0, total: 0)
                let report: @MainActor @Sendable (NoteLoadProgress) -> Void = { update in
                    progress = update; self.libraryState = .loading(update)
                }
                do {
                    if request == .older {
                        try await library.loadMoreHistory(activeRecordingID: activeRecordingID, pageSize: Configuration.historyPageSize, progress: report)
                    } else {
                        try await library.loadHistory(activeRecordingID: activeRecordingID, pageSize: Configuration.historyPageSize, progress: report)
                    }
                    failedHistoryRequest = nil
                    libraryState = .ready
                    log.notice("Loaded \(library.notes.count) notes")
                } catch {
                    let failure: NoteLoadFailure
                    if let reported = error as? NoteLoadFailure { failure = reported }
                    else { failure = NoteLoadFailure(operation: .openFolder, url: library.archive.directory, underlying: error) }
                    log.error("Loading notes failed: \(failure.technicalDetails, privacy: .public)")
                    failedHistoryRequest = request
                    libraryState = .failed(failure, progress: progress)
                }
                if request == .refresh { library.invalidateText() }
                guard needsHistoryRefresh, !editingNote else { break }
                needsHistoryRefresh = false
                request = .refresh
            }
        }
        historyTask = task
        return task
    }

    @objc private func deviceLocking() {
        keyboard?.end(error: nil)
    }

    @objc private func audioInterrupted(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        keyboard?.end(error: "Keyboard dictation was interrupted.")
        stopPlayback()
        finish(recordingError: nil)
    }

    func refreshKey() {
        switch GroqKeychain.storageStatus() {
        case .stored, .authorizationRequired: keyStored = true
        case .missing: keyStored = false
        case .failure(let code): error = "Keychain could not be read (\(code))."
        }
    }

    func startKeyboard() async throws {
        guard !isRecordingOrPreparing, worker == nil else {
            throw SottoError("Finish the current recording or transcription before starting keyboard dictation.")
        }
        preparing = true
        defer { preparing = false }
        error = nil
        await openLibraryIfNeeded()
        guard let library else { throw SottoError("Open the notes folder in Sotto first.") }
        guard canStartKeyboard else { throw SottoError("Add a Groq API key in Sotto Settings first.") }
        guard await Recorder.requestPermission() else {
            throw SottoError("Allow microphone access in Settings → Sotto to use keyboard dictation.")
        }
        try Task.checkCancellation()
        guard worker == nil, library.transcribingID == nil, canStartKeyboard else {
            throw SottoError("Check your Groq key and finish the current transcription before starting a session.")
        }
        stopPlayback()
        keyboard = try KeyboardSession(library: library, model: model, language: language, limit: maxRecordingSeconds) { [weak self] error in
            self?.keyboard = nil
            self?.error = error
        }
    }

    func toggleRecording() async {
        guard keyboard == nil else { error = "End keyboard dictation before recording a voice note."; return }
        if recording != nil { finish(recordingError: nil); return }
        guard !preparing else { return }
        preparing = true; error = nil
        defer { preparing = false }
        await openLibraryIfNeeded()
        guard !Task.isCancelled else { return }
        guard let library else {
            let message: String
            if case .failed(let failure, _) = libraryState {
                message = failure.localizedDescription
            } else {
                message = "The notes library is not ready after opening. Open Sotto to review the error and try again."
            }
            error = message
            log.error("Recording could not start: \(message, privacy: .public)")
            return
        }
        stopPlayback()
        log.notice("Requesting microphone permission")
        let allowed = await Recorder.requestPermission()
        guard !Task.isCancelled else { return }
        guard allowed else {
            log.error("Microphone permission denied")
            error = "Allow microphone access in iPhone Settings → Sotto to record a note."; return
        }
        log.notice("Microphone permission granted")
        do {
            let note = try library.create(model: model, language: language)
            log.notice("Starting recorder")
            do { try recorder.start(at: library.archive.audioURL(note), bitRate: Configuration.defaultAudioBitRate) }
            catch {
                try library.interruptRecording(note, error: error)
                throw error
            }
            recording = note
            captureLocation(for: note)
            log.notice("Recording \(note.id, privacy: .public)")
            let maximumSeconds = maxRecordingSeconds
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(maximumSeconds), tolerance: .zero) }
                catch { return }
                guard !Task.isCancelled else { return }
                self?.finish(recordingError: nil)
            }
        } catch {
            self.error = error.localizedDescription
            log.error("Recording could not start: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func finish(recordingError: String?) {
        guard let note = recording, let library else { return }
        deadline?.cancel(); deadline = nil; error = nil
        defer { recording = nil }
        do {
            try library.finishRecording(note, recordingError: recordingError, stop: { try recorder.stop() })
            log.notice("Saved audio \(note.id, privacy: .public)")
            process([note.id])
        } catch { self.error = error.localizedDescription }
    }

    private func process(_ ids: Set<String>) {
        guard let library, keyStored, UIApplication.shared.applicationState == .active else { return }
        // A second recording can finish while the previous upload is still running.
        guard worker == nil else { pendingTranscriptions.formUnion(ids); return }
        error = nil
        worker = Task {
            await library.process(ids: ids, key: { try GroqKeychain.read() }) { url, key, note in
                try await GroqClient().transcribe(file: url, key: key, record: note, trimWhitespace: Configuration.defaultTrimWhitespace)
            }
            worker = nil
            let next = pendingTranscriptions
            pendingTranscriptions.removeAll()
            if !next.isEmpty { process(next) }
        }
    }

    private func cancelTranscription() {
        // Drop requests from this session now. New ones may arrive before cancellation finishes.
        pendingTranscriptions.removeAll()
        worker?.cancel()
    }

    func suspend() {
        // Active recording continues in the background; cancelled uploads require retry.
        stopPlayback(); cancelTranscription()
    }

    func selectFolder(_ url: URL) throws {
        guard !openingLibrary, historyTask == nil else { throw SottoError("Wait for the notes folder to finish opening.") }
        guard !isRecordingOrPreparing, worker == nil else { throw SottoError("Finish recording and transcription before changing folders.") }
        guard locationRequests.isEmpty else { throw SottoError("Wait for recording location capture to finish before changing folders.") }
        error = nil
        stopPlayback()
        selectedFolder = url
        library = nil
        _ = startOpening()
    }

    func deleteKey() throws {
        try GroqKeychain.delete()
        keyboard?.end(error: nil)
        refreshKey()
        cancelTranscription()
    }

    func transcribe(_ ids: Set<String>, model: String, language: String?) throws {
        guard keyboard == nil else { throw SottoError("End keyboard dictation before transcribing other notes.") }
        guard worker == nil, library?.transcribingID == nil else { throw SottoError("Wait for the current transcription to finish.") }
        guard keyStored, let library else { throw SottoError("Add a Groq API key in Settings first.") }
        try library.transcribe(ids, model: model, language: language)
        process(ids)
    }

    func delete(_ ids: Set<String>) throws {
        if let playingID, ids.contains(playingID) { stopPlayback() }
        try library?.delete(ids)
        keyboard?.notesDeleted(ids)
    }

    func recover(_ id: String) throws {
        guard let library else { throw SottoError("The notes library is not ready.") }
        try library.recover(id, activeRecordingID: activeRecordingID)
    }

    private func captureLocation(for note: RecordingRecord) {
        guard locationEnabled else { return }
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationRequests[ObjectIdentifier(manager)] = (manager, note.id)
        manager.delegate = self
    }

    private func saveLocation(_ location: RecordingLocation?, message: String?, requestID: ObjectIdentifier) {
        guard let request = locationRequests.removeValue(forKey: requestID) else { return }
        request.manager.delegate = nil
        locationMessage = message
        guard let library else { return }
        do { try library.updateLocation(location, message: message, for: request.noteID, activeRecordingID: activeRecordingID) }
        catch { self.error = "Cannot save location: \(error.localizedDescription)" }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let requestID = ObjectIdentifier(manager)
        Task { @MainActor [weak self] in
            guard let self, self.locationEnabled else { return }
            if let request = self.locationRequests[requestID] {
                switch request.manager.authorizationStatus {
                case .authorizedAlways, .authorizedWhenInUse: request.manager.requestLocation()
                case .notDetermined: request.manager.requestWhenInUseAuthorization()
                default: self.saveLocation(nil, message: "Location access is disabled in iPhone Settings.", requestID: requestID)
                }
                return
            }
            switch self.locationManager.authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse:
                self.locationMessage = nil
            case .denied, .restricted: self.locationMessage = "Location access is disabled in iPhone Settings."
            default: break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let requestID = ObjectIdentifier(manager)
        let location = locations.last
        Task { @MainActor [weak self] in
            guard let self, self.locationEnabled else { return }
            guard let location, location.horizontalAccuracy >= 0, abs(location.timestamp.timeIntervalSinceNow) < 60 else {
                self.saveLocation(nil, message: "Location was unavailable when this recording started.", requestID: requestID); return
            }
            self.saveLocation(RecordingLocation(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude, accuracyMeters: location.horizontalAccuracy), message: nil, requestID: requestID)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let requestID = ObjectIdentifier(manager)
        Task { @MainActor [weak self] in
            self?.saveLocation(nil, message: "Location unavailable: \(error.localizedDescription)", requestID: requestID)
        }
    }

    func play(_ note: RecordingRecord) {
        if playingID == note.id { stopPlayback(); return }
        guard !isRecordingOrPreparing, let library else { return }
        error = nil
        do {
            stopPlayback()
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback)
            try session.setActive(true)
            do {
                playback = try NotePlayback(note, in: library.archive) { [weak self] message in
                    self?.stopPlayback()
                    if let message { self?.error = message }
                }
            } catch {
                do { try session.setActive(false) }
                catch let cleanupError {
                    throw SottoError("\(error.localizedDescription)\nThe audio session could not be deactivated: \(cleanupError.localizedDescription)")
                }
                throw error
            }
        } catch { self.error = error.localizedDescription }
    }

    func stopPlayback() {
        guard let playback else { return }
        playback.stop()
        self.playback = nil
        do { try AVAudioSession.sharedInstance().setActive(false) } catch { self.error = error.localizedDescription }
    }
}

/// Keeps folder access alive for the full load and the lifetime of the open library.
private final class NotesFolder: Sendable {
    let url: URL
    private let scoped: Bool

    init(selected: URL?, bookmarkURL: URL) throws {
        var target = selected
        do {
            if target == nil {
                let data: Data
                do { data = try Data(contentsOf: bookmarkURL) }
                catch CocoaError.fileReadNoSuchFile {
                    url = URL.documentsDirectory.appendingPathComponent("Recordings")
                    scoped = false
                    return
                }
                var stale = false
                target = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
                guard !stale else { throw SottoError("The saved folder access has expired. Choose the notes folder again.") }
            }
            guard let target, target.startAccessingSecurityScopedResource() else {
                throw SottoError("Access to the notes folder was denied. Choose the folder again to restore access.")
            }
            url = target
            scoped = true
        } catch { throw NoteLoadFailure(operation: .openFolder, url: target ?? bookmarkURL, underlying: error) }
    }

    func saveBookmark(to bookmarkURL: URL) throws {
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            try FileManager.default.createDirectory(at: bookmarkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bookmark.write(to: bookmarkURL, options: .atomic)
        } catch { throw NoteLoadFailure(operation: .saveFolder, url: bookmarkURL, underlying: error) }
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
}
