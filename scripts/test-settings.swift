import AppKit
import Carbon
import SottoCore

@main struct SettingsTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        var config = Configuration(recordingsDirectory: "~/Documents/Sotto")
        config.language = "jw" // Whisper's Javanese code can be absent from the macOS list.
        config.maxRecordingSeconds = 120
        config.microphone = Microphone(id: "fixture", name: "Disconnected microphone")
        try config.validate()
        var saved: Configuration?
        let settings = SettingsWindow(configuration: config, configurationURL: URL(fileURLWithPath: "/tmp/config.json"),
                                      updates: UpdateChecker(), onSave: { saved = $0 }, onClose: {})

        func buttons(in view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap { buttons(in: $0) }
        }
        let controls = buttons(in: settings.window!.contentView!)
        guard let shortcut = controls.compactMap({ $0 as? ShortcutButton }).first,
              let resetLimit = controls.first(where: { $0.accessibilityLabel() == "Reset Recording limit to default" }),
              let save = controls.first(where: { $0.title == "Save Changes" }) else {
            throw SottoError("Missing shortcut, recording limit reset, or save control in Settings.")
        }
        guard !save.isEnabled else { throw SottoError("Opening Settings changed the configuration.") }

        func capture(_ key: Int, flags: NSEvent.ModifierFlags) throws {
            guard shortcut.sendAction(shortcut.action, to: shortcut.target),
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                        timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                        isARepeat: false, keyCode: UInt16(key)),
                  shortcut.performKeyEquivalent(with: event) else { throw SottoError("Shortcut capture failed.") }
        }
        try capture(kVK_Escape, flags: [])
        guard !shortcut.recording, !save.isEnabled else { throw SottoError("Escape changed the shortcut.") }
        try capture(kVK_Space, flags: [.control, .option, .shift, .command])
        guard resetLimit.isEnabled, resetLimit.sendAction(resetLimit.action, to: resetLimit.target), !resetLimit.isEnabled else {
            throw SottoError("Resetting the recording limit failed.")
        }
        guard shortcut.title == "⌃⌥⇧⌘Space", save.isEnabled, save.sendAction(save.action, to: save.target) else {
            throw SottoError("Settings did not apply the new shortcut.")
        }
        config.maxRecordingSeconds = Configuration.defaultMaxRecordingSeconds
        config.hotkeyKeyCode = UInt32(kVK_Space)
        config.hotkeyModifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        guard saved == config else { throw SottoError("Saving the shortcut and resetting the limit changed other configuration fields.") }
        print("Settings preserved language and microphone selection while editing the shortcut and resetting the recording limit.")
    }
}
