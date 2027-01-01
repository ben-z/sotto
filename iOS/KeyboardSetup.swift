import SwiftUI

struct KeyboardStatus: View {
    @ObservedObject var session: KeyboardSession

    var body: some View {
        if session.ended {
            ProgressView("Ending session")
        } else {
            controls
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            switch session.status?.phase {
            case .none:
                ProgressView("Preparing microphone")
            case .recording(_, let started):
                HStack {
                    Label("Recording dictation", systemImage: "waveform").foregroundStyle(.red)
                    Text(started, style: .timer).monospacedDigit()
                }
            case .transcribing:
                ProgressView("Transcribing dictation")
            case .transcript:
                Label("Ready to insert from the keyboard", systemImage: "text.cursor")
            case .error(let message):
                Text(message).foregroundStyle(.red)
            case .ready:
                Label("Keyboard ready", systemImage: "checkmark.circle.fill").font(.headline)
                Text("Return to your text field. Hold the globe key and choose Sotto.")
                    .font(.subheadline).multilineTextAlignment(.center)
            }
            if let status = session.status {
                Text("Microphone on until \(status.expires, style: .time)").font(.caption).foregroundStyle(.secondary)
            }
            Button("End session", systemImage: "mic.slash.fill", role: .destructive) {
                session.end(error: nil)
            }.buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
    }
}

struct KeyboardSetup: View {
    @ObservedObject var store: NotesStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var settings = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let session = store.keyboard {
                        KeyboardStatus(session: session)
                    } else if !store.canStartKeyboard {
                        Button("Add a Groq API key", systemImage: "key") { settings = true }
                    } else if store.preparing {
                        ProgressView("Preparing microphone")
                    } else {
                        Button("Start keyboard session", systemImage: "mic.fill") {
                            Task {
                                do { try await store.startKeyboard() }
                                catch { store.error = error.localizedDescription }
                            }
                        }
                    }
                    if let error = store.error { Text(error).foregroundStyle(.red) }
                } footer: {
                    Text("The microphone stays on for \(KeyboardSession.idleMinutes) minutes after each dictation. Sotto discards idle audio. Record saves a note. Stop & Insert sends the clip to Groq.")
                }

                Section("Set up the keyboard") {
                    Text("Go to Settings → General → Keyboard → Keyboards → Add New Keyboard and choose Sotto.")
                    Text("Tap Sotto in the keyboard list and turn on **Allow Full Access**. This lets the keyboard send recording controls and receive the transcript.")
                    Button("Open Settings", systemImage: "gearshape") {
                        openURL(URL(string: UIApplication.openSettingsURLString)!)
                    }
                }

                Section("Dictate in another app") {
                    Text("Start a session here or run **Start keyboard dictation** in Shortcuts. In a text field, hold the globe key and choose Sotto.")
                    Text("Tap **Record** and speak when the button turns red. Tap **Stop & Insert** to type the transcript. If the cursor moves, tap **Insert** to confirm.")
                    Text("**Save Only** keeps the clip in your notes without sending it to Groq. Hiding the keyboard or reaching the recording limit also saves only audio.")
                    Text("Each clip lasts up to \(KeyboardSession.idleMinutes) minutes or your shorter recording limit. Tap **End** to turn off the microphone.")
                }

                Section("Privacy") {
                    Text("Your Groq key stays in Sotto’s private Keychain. The keyboard doesn’t read the text in your field or use the clipboard.")
                }
            }
            .navigationTitle("Keyboard dictation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(isPresented: $settings) { SettingsView(store: store) }
        }
    }
}
