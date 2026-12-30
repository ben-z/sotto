import AppKit
import Carbon

@MainActor
final class ShortcutButton: NSButton {
    var shortcut: Shortcut {
        didSet { endRecording() }
    }
    var changed: (() -> Void)?
    private(set) var recording = false

    init(shortcut: Shortcut) {
        self.shortcut = shortcut
        super.init(frame: .zero)
        bezelStyle = .rounded
        title = shortcut.displayName
        toolTip = "Click and press a shortcut. Escape cancels."
        target = self
        action = #selector(beginRecording)
    }

    required init?(coder: NSCoder) { fatalError("Created programmatically") }
    override var acceptsFirstResponder: Bool { true }

    @objc private func beginRecording() {
        window?.makeFirstResponder(self)
        recording = true
        title = "Press shortcut… (Esc cancels)"
    }

    private func endRecording() {
        recording = false
        title = shortcut.displayName
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        if event.keyCode == kVK_Escape {
            endRecording()
            return
        }
        guard let captured = Shortcut.capture(event) else {
            title = "Include Control, Option, or Command"
            return
        }
        shortcut = captured
        changed?()
    }
}
