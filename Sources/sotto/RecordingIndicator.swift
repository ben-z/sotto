import AppKit
import SottoCore

/// A display-edge status light, drawn only when the session changes state.
@MainActor
final class RecordingIndicator {
    private let panel: NSPanel
    private let light = RecordingLight(frame: RecordingLight.frameRect)

    init() {
        panel = NSPanel(contentRect: light.bounds, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = light
    }

    func update(_ state: Session.State, microphoneName: String?) {
        guard state != .idle && state != .error else {
            panel.orderOut(nil)
            return
        }
        light.update(state, microphoneName: microphoneName)
        let status = state == .preparing ? "waiting for microphone" : state.rawValue
        panel.setAccessibilityLabel(["Sotto \(status)", microphoneName].compactMap { $0 }.joined(separator: ", "))
        // Position once per recording; no cursor tracking or screen polling.
        // safeAreaInsets keeps the light below a physical camera notch. Using
        // frame rather than visibleFrame avoids moving with an auto-hidden Dock.
        if !panel.isVisible {
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let screen {
                panel.setFrameOrigin(NSPoint(x: screen.frame.midX - panel.frame.width / 2,
                                             y: screen.frame.maxY - screen.safeAreaInsets.top - panel.frame.height))
            }
        }
        panel.orderFrontRegardless()
    }
}

@MainActor
final class RecordingLight: NSView {
    static let frameRect = NSRect(x: 0, y: 0, width: 340, height: 24)
    private var state: Session.State = .idle
    private var microphoneName: String?

    func update(_ state: Session.State, microphoneName: String?) {
        self.state = state
        self.microphoneName = microphoneName
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        switch state {
        case .preparing, .recording:
            let waiting = state == .preparing
            let label = NSAttributedString(string: waiting ? "Waiting for mic" : "REC", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white
            ])
            let size = label.size()
            let microphone = microphoneName.map { name in
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingMiddle
                return NSAttributedString(string: name, attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor(white: 0.88, alpha: 1),
                    .paragraphStyle: style
                ])
            }
            let statusWidth = ceil(size.width) + 32
            let spacing: CGFloat = 8
            let nameWidth = microphone.map { min(ceil($0.size().width), bounds.width - 2 - statusWidth - 2 * spacing) }
            let width = statusWidth + (nameWidth.map { $0 + 2 * spacing } ?? 0)
            let pill = NSRect(x: floor(bounds.midX - width / 2), y: 1, width: width, height: 22)
            surround(pill)
            let dot = NSBezierPath(ovalIn: NSRect(x: pill.minX + 9, y: pill.midY - 4, width: 8, height: 8))
            if waiting {
                NSColor(srgbRed: 1, green: 0.76, blue: 0.35, alpha: 1).setStroke()
                dot.lineWidth = 2
                dot.stroke()
            } else {
                NSColor(srgbRed: 1, green: 0.35, blue: 0.31, alpha: 1).setFill()
                dot.fill()
            }
            label.draw(at: NSPoint(x: pill.minX + 23, y: floor(pill.midY - size.height / 2)))
            if let microphone, let nameWidth {
                let divider = pill.minX + statusWidth - 1
                NSColor(white: 1, alpha: 0.32).setFill()
                NSRect(x: divider, y: pill.midY - 6, width: 1, height: 12).fill()
                let height = ceil(microphone.size().height)
                microphone.draw(in: NSRect(x: divider + spacing, y: floor(pill.midY - height / 2),
                                           width: nameWidth, height: height))
            }
        case .stopping, .transcribing:
            let bar = NSRect(x: bounds.midX - 30, y: bounds.maxY - 7, width: 60, height: 6)
            surround(bar)
            NSColor(srgbRed: 0.42, green: 0.73, blue: 1, alpha: 1).setFill()
            for offset in [-16.0, 0, 16] {
                let segment = NSRect(x: bar.midX + offset - 5, y: bar.midY - 1.5, width: 10, height: 3)
                NSBezierPath(roundedRect: segment, xRadius: 1.5, yRadius: 1.5).fill()
            }
        case .idle, .error: break
        }
    }

    private func surround(_ rect: NSRect) {
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor(calibratedWhite: 0.09, alpha: 0.94).setFill()
        path.fill()
        NSColor(calibratedWhite: 1, alpha: 0.24).setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}
