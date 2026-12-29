import AppKit
import SottoCore

private extension NSPopUpButton {
    var selectedValue: String {
        get {
            guard let value = selectedItem?.representedObject as? String else {
                preconditionFailure("Expected a selected settings value.")
            }
            return value
        }
        set { select(choice(newValue)) }
    }

    func addChoice(_ title: String, value: String) {
        addItem(withTitle: title)
        lastItem!.representedObject = value
    }

    func choice(_ value: String) -> NSMenuItem {
        guard let item = itemArray.first(where: { $0.representedObject as? String == value }) else {
            preconditionFailure("Missing settings choice for \(value).")
        }
        return item
    }
}

/// Built on demand and released on close; the configuration file stays canonical.
@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate, NSTabViewDelegate, NSTextFieldDelegate {
    private let updates: UpdateChecker
    private let updateStatus = NSTextField(labelWithString: "")
    private let checkUpdates = NSButton(title: "Check for Updates", target: nil, action: nil)
    private let downloadUpdate = NSButton(title: "Download Update…", target: nil, action: nil)
    private let original: Configuration
    private var draft: Configuration
    private let defaults = Configuration(recordingsDirectory: Configuration.defaultRecordingsDirectory)
    private struct ResetRow {
        let button: NSButton
        let hint: NSTextField
        let caption: String
        let matches: (Configuration) -> Bool
        let reset: (inout Configuration) -> Void
    }
    private var resetRows: [ResetRow] = []
    private let resetAll = NSButton(title: "Reset All to Defaults", target: nil, action: nil)
    private let pathFeedback = NSTextField(labelWithString: "")
    private let duration = NSTextField(string: "")
    private let bitrate = NSTextField(labelWithString: "")
    private let saveConfiguration: (Configuration) throws -> Void
    private let didClose: () -> Void
    private let configurationURL: URL
    private lazy var diagnostics = DiagnosticsView(
        model: { [model] in model.selectedValue },
        needsAccessibility: { [paste] in paste.state == .on }
    )
    private let tabs = NSTabView()
    private let saveButton = NSButton(title: "Save Changes", target: nil, action: nil)
    private let language = NSPopUpButton()
    private let model = NSPopUpButton()
    private let mode = NSPopUpButton()
    private let microphone = NSPopUpButton()
    private let shortcutButton: ShortcutButton
    private let paste = NSButton(checkboxWithTitle: "Paste into the active app", target: nil, action: nil)
    private let automaticUpdates = NSButton(checkboxWithTitle: "Check for updates automatically", target: nil, action: nil)
    private let trim = NSButton(checkboxWithTitle: "Trim surrounding whitespace", target: nil, action: nil)
    private let folder = NSTextField(labelWithString: "")
    private let logs = LogsView(frame: .zero)

    init(configuration: Configuration, configurationURL: URL, updates: UpdateChecker, onSave: @escaping (Configuration) throws -> Void, onClose: @escaping () -> Void) {
        self.updates = updates
        shortcutButton = ShortcutButton(shortcut: configuration.shortcut)
        draft = configuration
        original = configuration; saveConfiguration = onSave; didClose = onClose
        self.configurationURL = configurationURL
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 760),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Sotto Settings"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        super.init(window: window)
        window.delegate = self
        shortcutButton.changed = { [weak self] in self?.updateButtons() }

        configureChoices()
        let general = makeGeneralTab()
        apply(configuration)
        for (title, view) in [("Settings", general), ("Status", diagnostics), ("Logs", logs)] {
            let tab = NSTabViewItem(identifier: title.lowercased())
            tab.label = title
            tab.view = view
            tabs.addTabViewItem(tab)
        }
        tabs.delegate = self
        updateButtons()

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        saveButton.target = self; saveButton.action = #selector(save)
        let buttons = NSStackView(views: [NSView(), cancel, saveButton])
        buttons.orientation = .horizontal; buttons.spacing = 8

        let content = window.contentView!
        for view in [tabs, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            tabs.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -16),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("SettingsWindow is created programmatically") }

    private func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }

    private func configureChoices() {
        language.addChoice("Automatic detection", value: "")
        let locale = Locale.current
        var codes = Locale.LanguageCode.isoLanguageCodes.map(\.identifier).filter { $0.count == 2 }
        if let code = original.language, !codes.contains(code) { codes.append(code) }
        let languages = codes.map { (code: $0, name: locale.localizedString(forLanguageCode: $0) ?? $0) }
        for (code, name) in languages.sorted(by: { $0.name < $1.name }) {
            language.addChoice("\(name) (\(code))", value: code)
        }
        for id in Configuration.supportedModels {
            model.addChoice(id, value: id)
        }
        model.toolTip = "Exact model ID sent to the Groq API"
        mode.addChoice("Hold to record, release to transcribe", value: "hold")
        mode.addChoice("Press to start, press again to stop", value: "toggle")
        microphone.setAccessibilityLabel("Microphone")
        microphone.toolTip = "Choose the built-in microphone to avoid waiting for Bluetooth headphones. This only changes Sotto’s input."
        microphone.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        microphone.lineBreakMode = .byTruncatingMiddle
        microphone.autoenablesItems = false
        microphone.target = self
        microphone.action = #selector(chooseMicrophone)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshMicrophones), name: NSPopUpButton.willPopUpNotification, object: microphone)
        for control in [language, model, mode, automaticUpdates, paste, trim] {
            control.target = self
            control.action = #selector(optionsChanged)
        }
        automaticUpdates.toolTip = "Checks GitHub at launch and daily. Updates appear in the Sotto menu; downloads are manual."
        folder.lineBreakMode = .byTruncatingMiddle
        folder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func makeSettingsGrid() -> NSGridView {
        let choose = NSButton(title: "Choose…", target: self, action: #selector(chooseFolder))
        let folderRow = NSStackView(views: [folder, choose])
        folderRow.orientation = .horizontal; folderRow.spacing = 8
        choose.setContentHuggingPriority(.required, for: .horizontal)
        let build = label(BuildInfo.version)
        build.isSelectable = true
        build.textColor = .secondaryLabelColor
        checkUpdates.target = updates; checkUpdates.action = #selector(UpdateChecker.check)
        downloadUpdate.target = updates; downloadUpdate.action = #selector(UpdateChecker.download)
        let versionRow = NSStackView(views: [build, checkUpdates])
        versionRow.orientation = .horizontal; versionRow.spacing = 8
        updateStatus.font = .systemFont(ofSize: 11)
        updateStatus.textColor = .secondaryLabelColor
        updateStatus.lineBreakMode = .byTruncatingTail
        let updateRow = NSStackView(views: [updateStatus, downloadUpdate])
        updateRow.orientation = .vertical; updateRow.alignment = .leading; updateRow.spacing = 4
        updates.onChange = { [weak self] in self?.refreshUpdates() }
        refreshUpdates()
        let defaults = self.defaults
        let defaultLanguage = language.choice(defaults.language ?? "").title
        let defaultFolder = (defaults.recordingsDirectory as NSString).abbreviatingWithTildeInPath
        let defaultSeconds = defaults.maxRecordingSeconds
        let defaultDuration = "\((defaultSeconds / 3600).formatted()) hours (\(defaultSeconds.formatted()) seconds)"
        let limitHours = Configuration.recordingSecondsRange.upperBound / 3600
        duration.setAccessibilityLabel("Maximum recording duration in seconds")
        duration.delegate = self
        bitrate.textColor = .secondaryLabelColor
        let durationRow = NSStackView(views: [duration, label("seconds · up to \(limitHours.formatted()) hours")])
        durationRow.orientation = .horizontal; durationRow.spacing = 8
        let grid = NSGridView(views: [
            [label("Version"), versionRow, NSGridCell.emptyContentView],
            [NSGridCell.emptyContentView, updateRow, NSGridCell.emptyContentView],
            settingRow("Language", control: language, caption: defaultLanguage, key: \.language),
            settingRow("Model", control: model, caption: defaults.model, key: \.model),
            settingRow("Shortcut", control: shortcutButton, caption: defaults.shortcut.displayName, key: \.shortcut),
            settingRow("Recording mode", control: mode, caption: "Hold to record", key: \.hotkeyMode),
            settingRow("Microphone", control: microphone, caption: "Follow macOS sound input", key: \.microphone),
            settingRow("Recordings", control: folderRow, caption: defaultFolder, key: \.recordingsDirectory,
                       matches: { $0.recordingsURL.standardizedFileURL == defaults.recordingsURL.standardizedFileURL }),
            settingRow("Output", control: paste, caption: paste.title, key: \.paste),
            settingRow("Text", control: trim, caption: trim.title, key: \.trimWhitespace),
            settingRow("Recording limit", control: durationRow, caption: defaultDuration, key: \.maxRecordingSeconds),
            [label("Audio format"), bitrate, NSGridCell.emptyContentView],
            settingRow("Updates", control: automaticUpdates, caption: "Automatic · launch and daily", key: \.automaticUpdateChecks)
        ])
        grid.rowSpacing = 8; grid.columnSpacing = 16
        grid.column(at: 0).width = 115
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.column(at: 2).width = 56
        grid.column(at: 2).xPlacement = .trailing
        grid.yPlacement = .center
        return grid
    }

    private func makeGeneralTab() -> NSView {
        let grid = makeSettingsGrid()
        let description = NSTextField(wrappingLabelWithString: "Changes apply when you save. Resets keep your recordings and API key.")
        description.textColor = .secondaryLabelColor
        resetAll.target = self; resetAll.action = #selector(resetAllSettings)
        let copyPath = NSButton(title: "Copy Configuration File Path", target: self, action: #selector(copyConfigPath))
        copyPath.toolTip = configurationURL.path
        let reveal = NSButton(title: "Reveal Configuration File", target: self, action: #selector(revealConfig))
        reveal.toolTip = "Select config.json in Finder"
        let fileActions = NSStackView(views: [copyPath, reveal])
        fileActions.orientation = .horizontal; fileActions.spacing = 8
        let fileHeading = label("Configuration file")
        fileHeading.font = .systemFont(ofSize: 13, weight: .semibold)
        let filePath = label(configurationURL.path)
        filePath.isSelectable = true; filePath.lineBreakMode = .byTruncatingMiddle
        filePath.toolTip = configurationURL.path
        filePath.font = .systemFont(ofSize: 11); filePath.textColor = .secondaryLabelColor
        pathFeedback.font = .systemFont(ofSize: 11); pathFeedback.textColor = .secondaryLabelColor
        let separator = NSBox(); separator.boxType = .separator
        let stack = NSStackView(views: [description, grid, resetAll, separator, fileHeading, filePath, fileActions, pathFeedback])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let general = NSScrollView()
        general.hasVerticalScroller = true
        general.autohidesScrollers = true
        general.drawsBackground = false
        let document = SettingsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        general.documentView = document
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: general.contentView.widthAnchor),
            document.leadingAnchor.constraint(equalTo: general.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: general.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            description.widthAnchor.constraint(equalTo: stack.widthAnchor),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            filePath.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return general
    }

    @objc private func refreshMicrophones() {
        let devices = Microphone.available.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let groups = Dictionary(grouping: devices, by: \.name)
        func title(_ device: Microphone) -> String {
            if let matches = groups[device.name], matches.count > 1, let index = matches.firstIndex(of: device) {
                return "\(index + 1) · \(device.name)"
            }
            return device.name
        }

        microphone.removeAllItems()
        if let current = Microphone.systemDefault {
            microphone.addItem(withTitle: "System default · \(title(current))")
        } else {
            microphone.addItem(withTitle: "System default · No input")
        }
        for input in devices {
            let item = microphone.menu!.addItem(withTitle: title(input), action: nil, keyEquivalent: "")
            item.representedObject = input
            if input.id == draft.microphone?.id { microphone.select(item) }
        }
        if let selected = draft.microphone, !devices.contains(where: { $0.id == selected.id }) {
            let item = microphone.menu!.addItem(withTitle: "Unavailable · \(selected.name)", action: nil, keyEquivalent: "")
            item.representedObject = selected
            item.isEnabled = false
            microphone.select(item)
        }
    }

    @objc private func chooseMicrophone() {
        draft.microphone = microphone.selectedItem!.representedObject as! Microphone?
        updateButtons()
    }

    func captureCurrentShortcut() -> Bool {
        guard window?.isKeyWindow == true, shortcutButton.recording else { return false }
        shortcutButton.shortcut = original.shortcut
        updateButtons()
        return true
    }

    func showIssue(_ error: String?) { diagnostics.showIssue(error) }

    func present(showStatus: Bool = false, error: String? = nil) {
        diagnostics.showIssue(error)
        diagnostics.refresh()
        if showStatus { tabs.selectTabViewItem(at: 1) }
        tabView(tabs, didSelect: tabs.selectedTabViewItem)
        NSApp.setActivationPolicy(.regular)
        showWindow(nil)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func chooseFolder() {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.canCreateDirectories = true; picker.allowsMultipleSelection = false
        picker.prompt = "Use Folder"
        picker.directoryURL = editedConfiguration.recordingsURL
        picker.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let url = picker.url else { return }
            self?.folder.stringValue = url.path; self?.folder.toolTip = url.path
            self?.updateButtons()
        }
    }

    @objc private func optionsChanged() { diagnostics.refresh(); updateButtons() }
    @objc private func copyConfigPath() {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(configurationURL.path, forType: .string) { pathFeedback.stringValue = "Configuration file path copied" }
        else { showError("Could not copy the configuration path.") }
    }
    @objc private func revealConfig() { NSWorkspace.shared.activateFileViewerSelecting([configurationURL]) }
    func controlTextDidChange(_ notification: Notification) { updateButtons() }

    private func settingRow<Value: Equatable>(_ title: String, control: NSView, caption: String,
                                               key: WritableKeyPath<Configuration, Value>,
                                               matches: ((Configuration) -> Bool)? = nil) -> [NSView] {
        let defaultValue = defaults[keyPath: key]
        let matches = matches ?? { $0[keyPath: key] == defaultValue }
        let reset: (inout Configuration) -> Void = { $0[keyPath: key] = defaultValue }
        let hint = label("")
        hint.font = .systemFont(ofSize: 11)
        let button = NSButton(title: "Reset", target: self, action: #selector(resetSetting(_:)))
        button.tag = resetRows.count
        button.setAccessibilityLabel("Reset \(title) to default")
        button.toolTip = "Reset \(title.lowercased()) to \(caption)"
        button.setContentHuggingPriority(.required, for: .horizontal)
        let field = NSStackView(views: [control, hint])
        field.orientation = .vertical; field.alignment = .leading; field.spacing = 3
        control.widthAnchor.constraint(equalTo: field.widthAnchor).isActive = true
        resetRows.append(ResetRow(button: button, hint: hint, caption: caption, matches: matches, reset: reset))
        return [label(title), field, button]
    }

    @objc private func resetSetting(_ sender: NSButton) {
        var config = editedConfiguration
        resetRows[sender.tag].reset(&config)
        apply(config)
        optionsChanged()
    }
    @objc private func resetAllSettings() { apply(defaults); optionsChanged() }

    private func apply(_ config: Configuration) {
        draft = config
        automaticUpdates.state = config.automaticUpdateChecks ? .on : .off
        language.selectedValue = config.language ?? ""
        model.selectedValue = config.model
        mode.selectedValue = config.hotkeyMode
        refreshMicrophones()
        paste.state = config.paste ? .on : .off
        trim.state = config.trimWhitespace ? .on : .off
        folder.stringValue = config.recordingsDirectory; folder.toolTip = config.recordingsDirectory
        if config.maxRecordingSeconds.isFinite { duration.stringValue = String(config.maxRecordingSeconds) }
        bitrate.stringValue = "AAC · \(config.audioBitRate / 1000) kbps"
        shortcutButton.shortcut = config.shortcut
    }
    override func cancelOperation(_ sender: Any?) { /* Escape must not discard Settings edits. */ }
    @objc private func cancel() { close() }
    private var editedConfiguration: Configuration {
        var config = draft
        config.shortcut = shortcutButton.shortcut
        let code = language.selectedValue
        config.language = code.isEmpty ? nil : code
        config.model = model.selectedValue
        config.hotkeyMode = mode.selectedValue
        config.recordingsDirectory = folder.stringValue
        config.trimWhitespace = trim.state == .on
        config.paste = paste.state == .on
        config.automaticUpdateChecks = automaticUpdates.state == .on
        config.maxRecordingSeconds = Double(duration.stringValue.trimmingCharacters(in: .whitespaces)) ?? .nan
        return config
    }

    @objc private func save() {
        let config = editedConfiguration
        do {
            try saveConfiguration(config); close()
        }
        catch { showError(error.localizedDescription) }
    }

    private func showError(_ message: String) {
        AppLog.shared.record(message, error: true)
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Could not complete this action"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    private func refreshUpdates() {
        updateStatus.stringValue = updates.status
        updateStatus.toolTip = updates.detail ?? updates.status
        checkUpdates.isEnabled = !updates.isChecking
        downloadUpdate.isHidden = updates.downloadItem.isHidden
    }

    private func updateButtons() {
        let config = editedConfiguration
        var hasOverrides = config.audioBitRate != defaults.audioBitRate
        for row in resetRows {
            let isDefault = row.matches(config)
            if !isDefault { hasOverrides = true }
            row.button.isEnabled = !isDefault
            row.hint.stringValue = "\(isDefault ? "Default" : "Override · Default"): \(row.caption)"
            row.hint.textColor = isDefault ? .secondaryLabelColor : .labelColor
        }
        resetAll.isEnabled = hasOverrides
        saveButton.isEnabled = config != original
        saveButton.keyEquivalent = tabs.selectedTabViewItem?.identifier as? String == "settings" ? "\r" : ""
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        logs.clearCopyFeedback()
        pathFeedback.stringValue = ""
        updateButtons()
        guard let window else { return }
        let tab = tabViewItem?.identifier as? String
        let height: CGFloat = tab == "settings" ? 850 : (tab == "logs" ? 400 : 650)
        var frame = window.frame
        let contentHeight = window.contentRect(forFrameRect: frame).height
        frame.origin.y += contentHeight - height
        frame.size.height += height - contentHeight
        if let screen = window.screen {
            frame.size.height = min(frame.height, screen.visibleFrame.height)
            frame.origin.y = max(frame.minY, screen.visibleFrame.minY)
        }
        window.setFrame(frame, display: true)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshMicrophones()
        diagnostics.refresh()
    }
    func windowWillClose(_ notification: Notification) {
        diagnostics.cancelCheck()
        updates.onChange = nil
        NSApp.setActivationPolicy(.accessory)
        didClose()
    }
}

private final class SettingsDocument: NSView {
    override var isFlipped: Bool { true }
}
