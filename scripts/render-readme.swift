import AppKit
import SottoCore

/// Documentation only: renders the real native views without recording or network calls.
@main struct ReadmeImages {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        NSApp.appearance = NSAppearance(named: .aqua)
        let output = URL(fileURLWithPath: "docs/images", isDirectory: true)
        func save(_ image: NSImage, _ name: String) throws {
            guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else { throw SottoError("Cannot render \(name)") }
            try png.write(to: output.appendingPathComponent(name))
        }
        let guide = NSImage(size: NSSize(width: 760, height: 300))
        guide.lockFocus()
        NSColor(srgbRed: 0.97, green: 0.96, blue: 0.94, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 760, height: 300).fill()
        func text(_ value: String, x: Double, y: Double, size: Double = 14, bold: Bool = false) {
            (value as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: NSColor(calibratedWhite: 0.18, alpha: 1)])
        }
        text("Wait for REC before you speak", x: 26, y: 257, size: 21, bold: true)
        text("Look at the top center of your display, just below the camera notch if your Mac has one.", x: 26, y: 233)
        let exampleMicrophone = "AirPods Pro"
        let steps: [(Session.State, String, String)] = [
            (.preparing, "Hold the shortcut", "Wait for a microphone signal."),
            (.recording, "Speak", "Sotto is recording your voice."),
            (.transcribing, "Release the shortcut", "Sotto is preparing your text.")
        ]
        for (i, entry) in steps.enumerated() {
            let center = Double(i) * 240 + 144
            let light = RecordingLight(frame: RecordingLight.frameRect)
            light.update(entry.0, microphoneName: entry.0 == .transcribing ? nil : exampleMicrophone)
            NSGraphicsContext.saveGraphicsState()
            let transform = NSAffineTransform()
            let scale = 1.2
            transform.translateX(by: center - light.bounds.midX * scale, yBy: entry.0 == .transcribing ? 144 : 154)
            transform.scale(by: scale)
            transform.concat()
            light.draw(light.bounds)
            NSGraphicsContext.restoreGraphicsState()
            func caption(_ string: String, y: CGFloat, font: NSFont) {
                let label = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: NSColor(calibratedWhite: 0.18, alpha: 1)])
                label.draw(at: NSPoint(x: center - label.size().width / 2, y: y))
            }
            caption(entry.1, y: 105, font: .systemFont(ofSize: 17, weight: .semibold))
            caption(entry.2, y: 82, font: .systemFont(ofSize: 13))
        }
        text("Indicators shown enlarged. The light disappears when Sotto finishes.", x: 26, y: 26, size: 13)
        guide.unlockFocus()
        try save(guide, "indicator-guide.png")

        let config = Configuration(recordingsDirectory: "~/Documents/Sotto")
        let settings = SettingsWindow(configuration: config, configurationURL: URL(fileURLWithPath: "/Users/you/Library/Application Support/Sotto/config.json"), updates: UpdateChecker(), onSave: { _ in throw SottoError("Documentation preview cannot save settings") }, onClose: {})
        settings.present(showStatus: false)
        settings.window?.makeFirstResponder(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard let window = settings.window else { fatalError("Settings window missing") }
            // A Bluetooth device name can contain its owner's name.
            @MainActor func maskMicrophone(in view: NSView) -> Bool {
                if let picker = view as? NSPopUpButton, picker.accessibilityLabel() == "Microphone" {
                    picker.selectedItem!.title = "System default · MacBook Microphone"
                    return true
                }
                return view.subviews.contains { maskMicrophone(in: $0) }
            }
            guard maskMicrophone(in: window.contentView!) else { fatalError("Microphone setting missing") }
            window.display()
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(window.windowNumber), output.appendingPathComponent("settings.png").path]
            do { try capture.run(); capture.waitUntilExit() } catch { fatalError("Screenshot failed: \(error)") }
            guard capture.terminationStatus == 0 else { fatalError("Screenshot capture failed") }
            settings.close()
            // Capture the real floating indicator over a harmless demo background.
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main!
            let backdrop = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            backdrop.backgroundColor = NSColor(srgbRed: 0.97, green: 0.96, blue: 0.94, alpha: 1)
            backdrop.isReleasedWhenClosed = false
            let note = NSTextField(labelWithString: "Sotto records without taking focus.")
            note.font = .systemFont(ofSize: 18)
            note.textColor = .secondaryLabelColor
            note.alignment = .center
            note.frame = NSRect(x: screen.frame.width / 2 - 300, y: screen.frame.height - screen.safeAreaInsets.top - 95, width: 600, height: 30)
            backdrop.contentView?.addSubview(note)
            backdrop.orderFrontRegardless()
            let indicator = RecordingIndicator()
            indicator.update(.recording, microphoneName: exampleMicrophone)
            let region = "\(Int(screen.frame.midX - 380)),\(Int(NSScreen.screens[0].frame.maxY - screen.frame.maxY + screen.safeAreaInsets.top)),760,140"
            func captureEdge(_ name: String) {
                let shot = Process(); shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                shot.arguments = ["-x", "-R", region, output.appendingPathComponent(name).path]
                do { try shot.run(); shot.waitUntilExit() } catch { fatalError("Indicator screenshot failed: \(error)") }
                guard shot.terminationStatus == 0 else { fatalError("Indicator screenshot capture failed") }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                captureEdge("recording.png")
                indicator.update(.transcribing, microphoneName: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    captureEdge("transcribing.png")
                    indicator.update(.idle, microphoneName: nil); backdrop.close()
                    print("Rendered indicator guide and captured native Settings, recording, and transcription states")
                    NSApp.stop(nil)
                    NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!, atStart: true)
                }
            }
        }
        NSApp.run()
    }
}
