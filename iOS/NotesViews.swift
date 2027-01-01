import SwiftUI
import UniformTypeIdentifiers
import SottoCore
import SottoUI

private func timestamp(_ note: RecordingRecord) -> String {
    let formatter = DateFormatter()
    formatter.timeZone = note.timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? .current
    formatter.setLocalizedDateFormatFromTemplate("MMM d yyyy jmm zzz")
    return formatter.string(from: note.startedAt)
}

private struct TranscriptionSelection: Identifiable {
    let ids: Set<String>
    var id: String { ids.sorted().joined(separator: ",") }
}

private struct HistoryStatus: View {
    @ObservedObject var store: NotesStore
    @State private var copiedDetails = false

    var body: some View {
        switch store.libraryState {
        case .loading(let progress):
            Section {
                switch progress {
                case .opening: ProgressView("Opening notes…")
                case .reading(let loaded, let total):
                    ProgressView(value: Double(loaded), total: Double(max(total, 1)))
                    Text("\(loaded) of \(total) notes loaded").foregroundStyle(.secondary)
                }
            } header: { Text("Loading earlier notes") }
        case .failed(let failure, let progress):
            Section {
                Text("Some earlier notes could not be loaded. You can still record.")
                if case .reading(let loaded, let total) = progress {
                    Text("\(loaded) of \(total) notes loaded").foregroundStyle(.secondary)
                }
                Button("Try again") { copiedDetails = false; Task { await store.retryHistory() } }
                DisclosureGroup("Technical details") {
                    Text(failure.technicalDetails).font(.caption).textSelection(.enabled)
                    Button(copiedDetails ? "Details copied" : "Copy details") {
                        UIPasteboard.general.string = failure.technicalDetails
                        copiedDetails = true
                    }
                }
            } header: { Text("Couldn’t load earlier notes") }
        case .idle, .ready: EmptyView()
        }
    }
}

private struct ErrorBanner: View {
    let message: String
    @State private var showingDetails = false

    var body: some View {
        HStack(alignment: .top) {
            Text(message).font(.callout).foregroundStyle(.red).lineLimit(2)
                .accessibilityIdentifier("error-summary")
            Spacer()
            Button("Details") { showingDetails = true }
        }
        .alert("Error details", isPresented: $showingDetails, presenting: message) { message in
            Button("Copy details") { UIPasteboard.general.string = message }
            Button("OK", role: .cancel) { }
        } message: { Text($0) }
    }
}

struct NotesView: View {
    @ObservedObject var store: NotesStore
    @ObservedObject var library: NoteLibrary
    @State private var settings = false
    @State private var keyboardSetup = false
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<String>()
    @State private var deleting = Set<String>()
    @State private var confirmDelete = false
    @State private var transcription: TranscriptionSelection?
    @State private var renaming: RecordingRecord?
    @State private var renameShown = false
    @State private var draftTitle = ""
    private var selectionBusy: Bool {
        library.notes.contains { selection.contains($0.id) && $0.hasUnfinishedOperation }
    }
    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                List(selection: $selection) {
                    if library.notes.isEmpty, case .ready = store.libraryState {
                        ContentUnavailableView("Your voice notes", systemImage: "waveform", description: Text("Record audio, then turn it into text with Groq. Original recordings are saved locally."))
                            .listRowBackground(Color.clear)
                    }
                    ForEach(library.notes) { note in
                        NavigationLink {
                            NoteView(store: store, library: library, id: note.id)
                        } label: {
                            RecordingSummary(note: note, isActive: note.id == store.activeRecordingID || note.id == library.transcribingID)
                        }
                        .accessibilityIdentifier("note-\(note.id)")
                        .tag(note.id)
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") {
                                renaming = note; draftTitle = note.title ?? note.generatedTitle ?? ""; renameShown = true
                            }.disabled(note.hasUnfinishedOperation && note.id != store.activeRecordingID && note.id != library.transcribingID)
                            Button("Transcribe…", systemImage: "waveform") {
                                transcription = TranscriptionSelection(ids: [note.id])
                            }.disabled(note.hasUnfinishedOperation)
                            Button("Delete", systemImage: "trash", role: .destructive) { requestDelete([note.id]) }
                                .disabled(note.hasUnfinishedOperation)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { requestDelete([note.id]) }
                                .disabled(note.hasUnfinishedOperation)
                        }
                    }
                    HistoryStatus(store: store)
                    if library.hasMoreHistory {
                        HistoryPagingFooter(viewport: geometry.frame(in: .global), loading: store.openingLibrary,
                                            canLoadMore: historyReady) {
                            Task { await store.loadMoreHistory() }
                        }
                    }
                }
                .refreshable { await store.loadLibrary() }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("Notes")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(editMode.isEditing ? "Done" : "Select") {
                        editMode = editMode.isEditing ? .inactive : .active; selection.removeAll()
                    }.disabled(!editMode.isEditing && (library.notes.isEmpty || store.isRecordingOrPreparing))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Keyboard dictation", systemImage: "keyboard") { keyboardSetup = true }
                        .disabled(store.recording != nil || editMode.isEditing)
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Settings", systemImage: "gearshape") { settings = true } }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    if let error = store.error ?? library.issue {
                        ErrorBanner(message: error)
                    }
                    if editMode.isEditing {
                        Text("\(selection.count) selected").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Transcribe…", systemImage: "waveform") { transcription = TranscriptionSelection(ids: selection) }
                            Spacer()
                            Button("Delete", systemImage: "trash", role: .destructive) { requestDelete(selection) }
                        }.disabled(selection.isEmpty || selectionBusy)
                        if selectionBusy { Text("Wait for active recordings and transcriptions to finish. Open an unfinished note to recover it.").font(.caption) }
                    } else if let keyboard = store.keyboard {
                        KeyboardStatus(session: keyboard)
                    } else {
                        if store.preparing { ProgressView("Preparing microphone") }
                        if let note = store.recording {
                            Text(note.startedAt, style: .timer).monospacedDigit().font(.title2)
                            Text("Recording · Original audio is retained").font(.caption).foregroundStyle(.secondary)
                        }
                        Button { Task { await store.toggleRecording() } } label: {
                            Label(store.recording == nil ? "Record a note" : "Stop recording", systemImage: store.recording == nil ? "mic.fill" : "stop.fill")
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 10)
                        }.buttonStyle(.borderedProminent).tint(store.recording == nil ? .accentColor : .red)
                            .disabled(store.preparing).accessibilityIdentifier("record-note")
                    }
                }.padding().background(.bar)
            }
            .onChange(of: store.recording?.id) { _, id in
                if id != nil { editMode = .inactive; selection.removeAll() }
            }
            .onChange(of: library.notes.map(\.id)) { _, ids in selection.formIntersection(ids) }
            .onChange(of: store.keyboard != nil) { _, active in
                if active { editMode = .inactive; selection.removeAll() }
            }
            .sheet(isPresented: $keyboardSetup) { KeyboardSetup(store: store) }
            .sheet(isPresented: $settings) { SettingsView(store: store) }
            .sheet(item: $transcription) { TranscribeSheet(store: store, ids: $0.ids) }
            .alert("Rename note", isPresented: $renameShown) {
                TextField("Title", text: $draftTitle)
                Button("Cancel", role: .cancel) { }
                Button("Save") {
                    if let renaming {
                        do { try library.rename(renaming, to: draftTitle, activeRecordingID: store.activeRecordingID) } catch { store.error = error.localizedDescription }
                    }
                }
            }
            .alert(deleting.count == 1 ? "Delete this note?" : "Delete \(deleting.count) notes?", isPresented: $confirmDelete) {
                Button("Cancel", role: .cancel) { }
                Button("Delete permanently", role: .destructive) {
                    do { try store.delete(deleting); selection.subtract(deleting) }
                    catch { store.error = error.localizedDescription }
                }
            } message: { Text("The recordings, transcripts, and edited notes will be permanently deleted.") }
        }
    }
    private var historyReady: Bool {
        if case .ready = store.libraryState { return true }
        return false
    }
    private func requestDelete(_ ids: Set<String>) { deleting = ids; confirmDelete = true }
}

struct NoteView: View {
    @ObservedObject var store: NotesStore
    @ObservedObject var library: NoteLibrary
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var renaming = false
    @State private var transcribing = false
    @State private var deleting = false
    @State private var draftTitle = ""
    @State private var error: String?
    private var note: RecordingRecord? { library.notes.first { $0.id == id } }
    private var isActive: Bool { id == store.activeRecordingID || id == library.transcribingID }
    var body: some View {
        if let note {
            List {
                Section {
                    Button { draftTitle = note.title ?? note.generatedTitle ?? ""; renaming = true } label: {
                        HStack { Text(note.displayTitle).font(.headline).foregroundStyle(.primary); Spacer(); Image(systemName: "pencil") }
                    }.accessibilityLabel("Rename note").disabled(note.hasUnfinishedOperation && !isActive)
                    Text(timestamp(note)).foregroundStyle(.secondary)
                    if let location = note.location {
                        Link(destination: URL(string: "https://maps.apple.com/?ll=\(location.latitude),\(location.longitude)")!) {
                            Label("Recording location", systemImage: "mappin.and.ellipse")
                        }.accessibilityIdentifier("recording-location")
                    } else { Text(note.locationStatus ?? "Location not recorded").font(.caption).foregroundStyle(.secondary) }
                    HStack {
                        Button(store.playingID == id ? "Stop playback" : "Play recording", systemImage: store.playingID == id ? "stop.fill" : "play.fill") { store.play(note) }
                            .disabled(store.isRecordingOrPreparing)
                        Spacer()
                        if let seconds = note.durationSeconds { Text(Duration.seconds(seconds), format: .time(pattern: .minuteSecond)).monospacedDigit().foregroundStyle(.secondary) }
                    }
                    ShareLink("Share audio", item: library.archive.audioURL(note))
                }
                Section {
                    NoteContent(library: library, id: id, canEdit: !note.hasUnfinishedOperation && !store.openingLibrary,
                                editingChanged: { store.editingNote = $0 })
                        .id(id)
                }
                Section {
                    if note.hasUnfinishedOperation && !isActive {
                        RecoverNoteButton {
                            do { try store.recover(id); error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    Button(note.transcriptionActionTitle) { transcribing = true }
                        .disabled(note.hasUnfinishedOperation)
                }
                Section { Button("Delete note", role: .destructive) { deleting = true }.disabled(note.hasUnfinishedOperation) }
            }
            .navigationTitle("Voice note").navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                if let error = error ?? store.error ?? library.issue {
                    ErrorBanner(message: error).padding().background(.bar)
                }
            }
            .onDisappear { store.stopPlayback() }
            .alert("Rename note", isPresented: $renaming) {
                TextField("Title", text: $draftTitle)
                Button("Cancel", role: .cancel) { }
                Button("Save") { do { try library.rename(note, to: draftTitle, activeRecordingID: store.activeRecordingID) } catch { self.error = error.localizedDescription } }
            }
            .alert("Delete this note?", isPresented: $deleting) {
                Button("Cancel", role: .cancel) { }
                Button("Delete permanently", role: .destructive) {
                    do { try store.delete([id]); dismiss() } catch { self.error = error.localizedDescription }
                }
            } message: { Text("The recording, transcript, and edited note will be permanently deleted.") }
            .sheet(isPresented: $transcribing) { TranscribeSheet(store: store, ids: [id]) }

        }
    }
}

struct TranscribeSheet: View {
    @ObservedObject var store: NotesStore
    let ids: Set<String>
    var body: some View {
        TranscriptionSheet(count: ids.count, model: store.model, language: store.language, keyStored: store.keyStored) { model, language in
            try store.transcribe(ids, model: model, language: language)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("notes.model") private var model = Configuration.defaultModel
    @AppStorage("notes.language") private var language = Configuration.defaultLanguage
    @AppStorage("notes.maxRecordingSeconds") private var maxRecordingSeconds = Configuration.defaultMaxRecordingSeconds
    @State private var key = ""
    @State private var folderPicker = false
    @State private var folderError: String?
    @State private var checking = false
    @State private var keyResult: Result<String, Error>?

    private func buildInfo(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else {
            preconditionFailure("Required app build metadata is missing: \(key)")
        }
        return value
    }

    private func verifyKey(_ candidate: String) async throws {
        #if DEBUG && targetEnvironment(simulator)
        // UI tests cover presentation/persistence; core tests cover HTTP parsing.
        if ProcessInfo.processInfo.arguments.contains("--reject-key-check") {
            throw SottoError("Key verification rejected by the UI-test fixture.")
        }
        #endif
        try await GroqClient().verifyKey(candidate, model: model)
    }

    private var recordingMinutes: Binding<Int> {
        Binding(get: { Int(maxRecordingSeconds / 60) }, set: { minutes in
            let seconds = Double(max(minutes, 1)) * 60
            maxRecordingSeconds = min(seconds, Configuration.recordingSecondsRange.upperBound)
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Transcription") {
                    Text(store.keyStored ? "API key saved in this iPhone’s Keychain" : "Add a Groq API key to transcribe your recordings.")
                    SecureField(store.keyStored ? "Replace API key" : "Groq API key", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled().disabled(checking)
                    Button(checking ? "Checking key…" : "Save and check key") {
                        Task {
                            let candidate = key.trimmingCharacters(in: .whitespacesAndNewlines)
                            checking = true; keyResult = nil
                            defer { checking = false }
                            do {
                                try await verifyKey(candidate)
                                try GroqKeychain.save(candidate); key = ""; store.refreshKey()
                                keyResult = .success("Key verified and saved. Open a recording and select Transcribe.")
                            } catch { keyResult = .failure(error) }
                        }
                    }.disabled(checking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Link("Create a Groq API key", destination: URL(string: "https://console.groq.com/keys")!)
                    if store.keyStored {
                        Button("Delete API key", role: .destructive) {
                            do { try store.deleteKey(); keyResult = .success("API key deleted. Your recordings are retained.") }
                            catch { keyResult = .failure(error) }
                        }.disabled(checking)
                    }
                    if let keyResult {
                        switch keyResult {
                        case .success(let message): Text(message).font(.callout).foregroundStyle(.secondary)
                        case .failure(let error): Text(error.localizedDescription).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                }
                Section {
                    LanguagePicker(selection: $language)
                    Picker("Model", selection: $model) {
                        ForEach(Configuration.supportedModels, id: \.self) { Text($0) }
                    }
                } footer: { Text("Applies to new recordings. Audio is sent to Groq for transcription using your key.") }
                Section("Recording limit") {
                    Stepper(value: recordingMinutes, in: 1...Int(Configuration.recordingSecondsRange.upperBound / 60)) {
                        HStack {
                            Text("Minutes")
                            TextField("Minutes", value: recordingMinutes, format: .number)
                                .keyboardType(.numberPad).monospacedDigit().multilineTextAlignment(.trailing)
                                .accessibilityLabel("Maximum recording duration in minutes")
                        }
                    }
                    Button("Reset to 3 hours") { maxRecordingSeconds = Configuration.defaultMaxRecordingSeconds }
                        .disabled(maxRecordingSeconds == Configuration.defaultMaxRecordingSeconds)
                    Text("Applies to new recordings. Default: 180 minutes (3 hours). Groq account quotas still apply to transcription.").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Save recording location", isOn: $store.locationEnabled)
                    if let message = store.locationMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                } footer: { Text("Capture one location when a recording starts. Coordinates stay in your local note metadata and are not sent to Groq. No background location tracking.") }
                Section("Storage") {
                    if let directory = store.library?.archive.directory {
                        Text("Library: \(directory.lastPathComponent)")
                        DisclosureGroup("Folder location") { Text(directory.path).font(.caption).textSelection(.enabled) }
                    }
                    Button("Choose library folder") { folderError = nil; folderPicker = true }
                        .disabled(store.isRecordingOrPreparing || store.openingLibrary)
                    Text("The default folder is Files → On My iPhone → Sotto → Recordings. Choosing a folder opens its notes; existing notes stay in their current folder.").font(.caption).foregroundStyle(.secondary)
                    if let folderError { Text(folderError).font(.caption).foregroundStyle(.red) }
                    Text("Audio, the original transcript, and your edits are kept together. Back up this folder before deleting the app.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Action Button") {
                    Text("In iPhone Settings → Action Button, choose Shortcut, then Sotto → Record a voice note.")
                    Text("The shortcut opens Sotto to record. Run it again or tap Stop to save. Recording continues when you lock your iPhone. Tap Stop in Sotto to finish.").font(.caption).foregroundStyle(.secondary)
                }
                Section("About") {
                    LabeledContent("Version", value: buildInfo("CFBundleShortVersionString"))
                    LabeledContent("Build", value: buildInfo("CFBundleVersion"))
                    LabeledContent("Revision") {
                        Text(buildInfo("SottoGitRevision")).monospaced().textSelection(.enabled)
                    }
                }
            }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
                .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder]) { result in
                    do { try store.selectFolder(result.get()); dismiss() }
                    catch { folderError = error.localizedDescription }
                }
        }
    }
}
