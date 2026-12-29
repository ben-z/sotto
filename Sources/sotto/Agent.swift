import AppKit
import ApplicationServices
import AVFoundation
import SottoCore

@MainActor
final class Agent: NSObject, NSApplicationDelegate {
    private var session: Session
    private var recordingsWindow: RecordingsWindow?
    private var settingsWindow: SettingsWindow?
    private let updates = UpdateChecker()
    private var hotkey: Hotkey?
    private let statusLine = NSMenuItem(title: "Ready", action: nil, keyEquivalent: "")
    private let recordingAction = NSMenuItem(title: "", action: #selector(toggle), keyEquivalent: "")
    private let cancelAction = NSMenuItem(title: "Cancel (keep audio)", action: #selector(cancel), keyEquivalent: "")
    private let copyAction = NSMenuItem(title: "Copy Last Transcript", action: #selector(copyLastTranscript), keyEquivalent: "")
    private lazy var item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let indicator = RecordingIndicator()
    private var signals: [DispatchSourceSignal] = []
    private var pasteTarget: NSRunningApplication?
    private var lockFD: Int32 = -1

    init(configuration: Configuration) throws {
        session = try Session(configuration: configuration)
        super.init()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            mainMenu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let appMenu = submenu("Sotto")
        appMenu.addItem(withTitle: "About Sotto", action: #selector(about), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Sotto", action: #selector(quit), keyEquivalent: "q").target = self
        let fileMenu = submenu("File")
        fileMenu.addItem(withTitle: "Recordings…", action: #selector(openRecordings), keyEquivalent: "1").target = self
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let editMenu = submenu("Edit")
        for (title, action, key) in [
            ("Undo", Selector(("undo:")), "z"),
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a")
        ] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        AppLog.shared.record("Started · \(BuildInfo.diagnostics)")
        do {
            try FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
            lockFD = Darwin.open(Paths.support.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw SottoError("Another Sotto agent is already running, or the lock file is unavailable.") }
            hotkey = try registerShortcut(session.configuration)
            guard let resources = Bundle.main.resourceURL else { throw SottoError("Sotto app resources are missing.") }
            guard let button = item.button else { throw SottoError("Sotto’s menu bar button is unavailable.") }
            button.image = try SottoStatusArtwork.load(from: resources.appendingPathComponent("SottoStatus"))
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel("Sotto")
            item.menu = makeStatusMenu()
            connectSession()
            installSignal(SIGUSR1) { [weak self] in self?.toggle() }
            installSignal(SIGUSR2) { [weak self] in self?.cancel() }
            installSignal(SIGTERM) { [weak self] in self?.quit() }
            installSignal(SIGINT) { [weak self] in self?.quit() }
            update()
            updates.configure(automatic: session.configuration.automaticUpdateChecks)
            // Healthy launches stay in the menu bar.
            if GroqKeychain.storageStatus() != .stored || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized || (session.configuration.paste && !AXIsProcessTrusted()) {
                presentSettings(showStatus: true, error: nil)
            }
        } catch {
            fputs("Sotto startup failed: \(error.localizedDescription)\n", stderr)
            do { try JSONFile.write(["state": "startup_failed", "message": error.localizedDescription], to: Paths.status) }
            catch { AppLog.shared.record("Cannot save startup status: \(error.localizedDescription)", error: true) }
            CLI.showStartupError(error)
            exit(1)
        }
    }

    private func registerShortcut(_ config: Configuration) throws -> Hotkey {
        var capturedBySettings = false
        return try Hotkey(config.shortcut) { [weak self] pressed in
            guard let self else { return }
            if pressed {
                capturedBySettings = self.settingsWindow?.captureCurrentShortcut() == true
                if !capturedBySettings { self.toggle() }
            } else if !capturedBySettings && self.session.configuration.hotkeyMode == "hold" {
                Task { await self.session.finish() }
            }
        }
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        for entry in [recordingAction, cancelAction, copyAction] { entry.target = self }
        menu.addItem(recordingAction)
        menu.addItem(cancelAction)
        menu.addItem(.separator())
        menu.addItem(copyAction)
        menu.addItem(withTitle: "Recordings…", action: #selector(openRecordings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(updates.downloadItem)
        menu.addItem(withTitle: "Settings…", action: #selector(editConfig), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Quit Sotto", action: #selector(quit), keyEquivalent: "").target = self
        return menu
    }

    private func installSignal(_ number: Int32, action: @escaping @MainActor () -> Void) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { action() } }
        source.resume(); signals.append(source)
    }

    @objc private func toggle() {
        guard recordingsWindow?.busy != true else { NSSound.beep(); return }
        switch session.state {
        case .preparing, .recording:
            Task { await session.finish() }
        case .stopping, .transcribing:
            NSSound.beep()
        case .idle, .error:
            guard !session.configuration.paste || AXIsProcessTrusted() else {
                reportError(SottoError("Allow Accessibility access in System Settings to use auto-paste, or turn auto-paste off in Sotto Settings."))
                return
            }
            pasteTarget = NSWorkspace.shared.frontmostApplication
            Task { await session.begin() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        editConfig()
        return true
    }

    @objc private func about() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "Sotto",
            .applicationVersion: BuildInfo.displayVersion])
        NSApp.activate()
    }

    @objc private func copyLastTranscript() {
        do { try copyToClipboard(session.lastTranscript) }
        catch { reportError(error) }
    }

    @objc private func cancel() { Task { await session.cancel() } }
    @objc private func openRecordings() {
        do {
            if recordingsWindow == nil {
                recordingsWindow = try RecordingsWindow(session: session, onClose: { [weak self] in self?.recordingsWindow = nil })
            }
            recordingsWindow?.refresh()
            recordingsWindow?.present()
        } catch { reportError(error) }
    }
    @objc private func editConfig() {
        let message = session.state == .error ? session.message : nil
        presentSettings(showStatus: message != nil, error: message)
    }
    private func reportError(_ error: Error) {
        AppLog.shared.record(error.localizedDescription, error: true)
        NSSound.beep()
        presentSettings(showStatus: true, error: error.localizedDescription)
    }
    private func presentSettings(showStatus: Bool, error: String?) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindow(configuration: session.configuration, configurationURL: Paths.config, updates: updates, onSave: { [weak self] config in
                guard let self else { throw SottoError("Sotto is shutting down.") }
                try self.applyConfiguration(config)
            }, onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow?.present(showStatus: showStatus, error: error)
    }
    private func applyConfiguration(_ config: Configuration) throws {
        guard recordingsWindow?.busy != true, session.state == .idle || session.state == .error else {
            throw SottoError("Finish the current recording/transcription before saving settings.")
        }
        guard try Configuration.load(from: Paths.config) == session.configuration else {
            throw SottoError("Configuration was edited outside Sotto. Restart to load those changes before saving here.")
        }
        if config.paste && !session.configuration.paste {
            guard AXIsProcessTrusted() else { throw SottoError("Grant Sotto Accessibility access, then click Save again.") }
        }
        let replacement = try Session(configuration: config)
        let shortcutChanged = config.shortcut != session.configuration.shortcut
        let newHotkey = shortcutChanged ? try registerShortcut(config) : nil
        do { try config.save(to: Paths.config) }
        catch { newHotkey?.stop(); throw error }
        if let newHotkey { hotkey?.stop(); hotkey = newHotkey }
        recordingsWindow?.close()
        session = replacement
        updates.configure(automatic: config.automaticUpdateChecks)
        AppLog.shared.record("Settings saved")
        connectSession()
        update()
    }

    private func connectSession() {
        session.onChange = { [weak self] in self?.update() }
        session.onMicrophoneSelected = { [weak self] in self?.updateIndicators() }
        session.onTranscript = { [weak self] text in try self?.deliver(text) }
    }

    @objc private func quit() {
        guard recordingsWindow?.busy != true else { recordingsWindow?.present(); NSSound.beep(); return }
        Task {
            await session.cancel()
            // Filter before bridging to async so the initial .stopping value can't
            // consume demand while the microphone encoder finishes closing.
            if session.state == .stopping {
                let finished = session.$state.first(where: { @Sendable state in state != .stopping })
                for await _ in finished.values { break }
            }
            do { try JSONFile.write(["state": "stopped", "message": "Agent exited"], to: Paths.status) }
            catch { AppLog.shared.record("Cannot save shutdown status: \(error.localizedDescription)", error: true) }
            AppLog.shared.record("Sotto stopped")
            NSApp.terminate(nil)
        }
    }

    private func updateIndicators() {
        let state = session.state
        switch state {
        case .idle: statusLine.title = "Ready · " + session.configuration.shortcut.displayName
        case .preparing: statusLine.title = "Waiting for mic"
        case .recording: statusLine.title = "Recording"
        case .stopping: statusLine.title = "Stopping microphone…"
        case .transcribing: statusLine.title = "Transcribing…"
        case .error: statusLine.title = "Needs attention"
        }
        if let name = session.microphoneName { statusLine.title += " · \(name)" }
        statusLine.isHidden = state == .idle
        statusLine.toolTip = session.microphoneName == nil ? session.message : statusLine.title
        let capturing = state == .recording || state == .preparing
        recordingAction.title = capturing ? "Stop Recording" : "Start Recording · " + session.configuration.shortcut.displayName
        recordingAction.isHidden = state == .stopping || state == .transcribing
        cancelAction.isHidden = !capturing && state != .stopping && state != .transcribing
        copyAction.isEnabled = !session.lastTranscript.isEmpty

        item.button?.setAccessibilityValue(statusLine.toolTip)
        item.button?.toolTip = statusLine.toolTip
        switch state {
        case .preparing: item.button?.title = " WAIT"
        case .recording: item.button?.title = " REC"
        default: item.button?.title = ""
        }
        indicator.update(state, microphoneName: session.microphoneName)
    }

    private func update() {
        recordingsWindow?.refresh()
        updateIndicators()
        settingsWindow?.showIssue(session.state == .error ? session.message : nil)
        AppLog.shared.record(session.state == .error ? session.message : "\(session.state.rawValue): \(session.message)", error: session.state == .error)
        do { try JSONFile.write(["state": session.state.rawValue, "message": session.message], to: Paths.status) }
        catch { AppLog.shared.record("Cannot save status: \(error.localizedDescription)", error: true) }
        if session.state == .error {
            NSSound.beep()
            if session.retainedRecordingID != nil { openRecordings() }
            else { editConfig() }
        }
    }

    private func copyToClipboard(_ text: String) throws {
        guard !text.isEmpty else { throw SottoError("There is no transcript to copy yet.") }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { throw SottoError("Cannot write transcript to clipboard.") }
    }

    private func deliver(_ text: String) throws {
        try copyToClipboard(text)
        guard session.configuration.paste else { return }
        guard AXIsProcessTrusted() else { throw SottoError("Accessibility permission missing; transcript is on clipboard.") }
        guard let pasteTarget, NSWorkspace.shared.frontmostApplication?.processIdentifier == pasteTarget.processIdentifier else {
            throw SottoError("Foreground app changed while recording; transcript is on clipboard. Paste manually.")
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: false) else { throw SottoError("Cannot create paste event; transcript is on clipboard.") }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
    }
}
