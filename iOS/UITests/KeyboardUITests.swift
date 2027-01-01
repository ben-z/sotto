#if targetEnvironment(simulator)
import XCTest

/// Uses a disposable simulator. The independent text field belongs to Contacts.
/// No contact is saved and only the Debug simulator substitutes a Groq response.
@MainActor
final class KeyboardUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testKeyboardRequiresAnAPIKey() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["Keyboard dictation"].tap()
        XCTAssertTrue(app.buttons["Add a Groq API key"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Start keyboard session"].exists)
        app.buttons["Add a Groq API key"].tap()
        XCTAssertTrue(app.secureTextFields["Groq API key"].waitForExistence(timeout: 5))
    }

    private func setUpKeyboard(fullAccess: Bool) {
        // Register the extension before opening Settings. A permission change can terminate its host.
        let app = XCUIApplication()
        app.launch()
        app.terminate()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        settings.staticTexts["General"].firstMatch.tap()
        let keyboard = settings.tables.staticTexts["Keyboard"].firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        keyboard.tap()
        let list = settings.descendants(matching: .any)["KEYBOARDS"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        list.tap()
        let addNew = settings.cells["AddNewKeyboard"]
        XCTAssertTrue(addNew.waitForExistence(timeout: 5))
        let sotto = settings.cells["dev.sotto.notes.keyboard"]
        if !sotto.exists {
            addNew.tap()
            let entry = settings.cells["dev.sotto.notes"]
            XCTAssertTrue(entry.waitForExistence(timeout: 5))
            entry.tap()
        }
        XCTAssertTrue(sotto.waitForExistence(timeout: 5))
        sotto.tap()
        let access = settings.switches["Allow Full Access"]
        XCTAssertTrue(access.waitForExistence(timeout: 5))
        let expected = fullAccess ? "1" : "0"
        if access.value as? String != expected {
            access.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            if fullAccess { settings.alerts.buttons["Allow"].tap() }
            XCTAssertEqual(access.value as? String, expected)
        }
        settings.terminate()
    }

    private func openKeyboard() -> XCUIApplication {
        let contacts = XCUIApplication(bundleIdentifier: "com.apple.MobileAddressBook")
        contacts.launch()
        contacts.buttons["Add"].firstMatch.tap()
        let first = contacts.textFields["First name"]
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        let primary = contacts.buttons["keyboard-primary"]
        if !primary.exists && !contacts.keyboards.firstMatch.exists { first.tap() }
        if !primary.exists {
            // A new simulator can show the QuickPath tutorial over the keyboard.
            let tutorial = contacts.buttons["Continue"]
            if tutorial.exists { tutorial.tap() }
            contacts.buttons["Next keyboard"].firstMatch.press(forDuration: 1)
            contacts.tables["InputSwitcherTable"].staticTexts["Sotto"].tap()
        }
        XCTAssertTrue(primary.waitForExistence(timeout: 8))
        return contacts
    }

    private func startSession() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-fixture"]
        app.launch()
        app.buttons["Keyboard dictation"].tap()
        capture("Set up keyboard dictation", in: app)
        app.buttons["Start keyboard session"].tap()
        XCTAssertTrue(app.staticTexts["Keyboard ready"].waitForExistence(timeout: 8))
        capture("Keyboard ready", in: app)
        return app
    }

    private func expectText(_ text: String, in field: XCUIElement) {
        let received = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 8), .completed)
    }

    func testTypingWithoutFullAccess() {
        setUpKeyboard(fullAccess: false)
        let contacts = openKeyboard()
        XCTAssertFalse(contacts.buttons["keyboard-primary"].isEnabled)
        XCTAssertTrue(contacts.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Allow Full Access'")).firstMatch.exists)
        capture("Sotto without Full Access", in: contacts)
        contacts.buttons["Period"].tap()
        expectText(".", in: contacts.textFields["First name"])
        contacts.buttons["Delete"].tap()
        contacts.buttons["Next keyboard"].firstMatch.tap()
        XCTAssertTrue(contacts.buttons["keyboard-primary"].waitForNonExistence(timeout: 5))
        contacts.terminate()
    }

    func testStartingFromShortcutsAndLeavingContactsSavesOnlyAudio() {
        setUpKeyboard(fullAccess: true)
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-fixture"]
        app.launch()
        let notes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'note-'"))
        let before = Set(notes.allElementsBoundByIndex.map(\.identifier))
        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        shortcuts.launch()
        // The first tab and its back button are called Shortcuts on iOS 18 and Library on iOS 26.
        let library = shortcuts.tabBars.buttons.firstMatch
        library.tap()
        let back = shortcuts.navigationBars.buttons[library.label]
        if back.exists { back.tap() }
        let sotto = shortcuts.buttons["Sotto"]
        XCTAssertTrue(sotto.waitForExistence(timeout: 10))
        sotto.tap()
        let action = shortcuts.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Start keyboard dictation")).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        action.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        app.activate()
        XCTAssertTrue(app.staticTexts["Keyboard ready"].waitForExistence(timeout: 8))
        let contacts = openKeyboard()
        contacts.buttons["Record"].tap()
        XCTAssertTrue(contacts.buttons["Stop & Insert"].waitForExistence(timeout: 6))
        // Stay visible longer than the cutoff for an abruptly terminated keyboard.
        Thread.sleep(forTimeInterval: 6)
        XCTAssertEqual(contacts.buttons["keyboard-primary"].label, "Stop & Insert")
        app.activate()
        XCTAssertTrue(app.staticTexts["Keyboard ready"].waitForExistence(timeout: 8))
        // The session controls can push older rows out of the visible list.
        let newest = notes.firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        XCTAssertFalse(before.contains(newest.identifier))
        XCTAssertTrue(newest.label.hasSuffix("Audio saved"), newest.label)
        app.buttons["End session"].tap()
        XCTAssertTrue(app.buttons["record-note"].waitForExistence(timeout: 5))
        contacts.terminate()
    }

    func testKeyboardDetectsSottoExitingDuringRecordingOrTranscription() {
        setUpKeyboard(fullAccess: true)
        for transcribing in [false, true] {
            let app = startSession()
            let contacts = openKeyboard()
            contacts.buttons["Record"].tap()
            let stop = contacts.buttons["Stop & Insert"]
            XCTAssertTrue(stop.waitForExistence(timeout: 6))
            if transcribing {
                stop.tap()
                XCTAssertEqual(contacts.buttons["keyboard-primary"].label, "Transcribing…")
            }
            app.terminate()
            let warning = contacts.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sotto stopped responding'")).firstMatch
            XCTAssertTrue(warning.waitForExistence(timeout: 8))
            XCTAssertFalse(contacts.buttons["keyboard-primary"].isEnabled)
            contacts.terminate()
        }
    }

    func testDictationInAnotherApp() {
        setUpKeyboard(fullAccess: true)
        let app = startSession()
        let contacts = openKeyboard()
        let first = contacts.textFields["First name"]
        let last = contacts.textFields["Last name"]
        let record = contacts.buttons["Record"]
        let stop = contacts.buttons["Stop & Insert"]
        let text = "Hello from Sotto."
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        capture("Sotto keyboard in Contacts", in: contacts)
        record.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 6))
        capture("Recording in Contacts", in: contacts)
        stop.tap()
        expectText(text, in: first)
        capture("Inserted transcript", in: contacts)

        record.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 6))
        stop.tap()
        last.tap()
        let insert = contacts.buttons.matching(identifier: "keyboard-primary").matching(NSPredicate(format: "label == 'Insert'")).firstMatch
        XCTAssertTrue(insert.waitForExistence(timeout: 8))
        XCTAssertEqual(first.value as? String, text)
        XCTAssertNotEqual(last.value as? String, text)
        capture("Focus changed during transcription", in: contacts)
        insert.tap()
        expectText(text, in: last)
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        record.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 6))
        contacts.buttons["Save Only"].tap()
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        XCTAssertEqual(last.value as? String, text)
        contacts.buttons["End session"].tap()
        XCTAssertTrue(contacts.buttons["Dictation unavailable"].waitForExistence(timeout: 5))
        contacts.terminate()
        app.activate()
        XCTAssertTrue(app.buttons["Start keyboard session"].waitForExistence(timeout: 5))
    }
}
#endif
