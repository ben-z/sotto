import UIKit

final class KeyboardViewController: UIInputViewController {
    private let message = UILabel()
    private let primary = UIButton(type: .system)
    private let secondary = UIButton(type: .system)
    private let end = UIButton(type: .system)
    private let globe = UIButton(type: .system)
    private var channel: DictationChannel?
    private var observer: DictationChannel.Observation?
    private var deadline: Task<Void, Never>?
    private var status: DictationStatus?
    private var destination: (recording: UUID, document: UUID)?
    private var recordingRequest: UUID?
    private var lastResponse = ContinuousClock.now
    private var recorder: DictationChannel.Observation?
    private var visible = false

    override func viewDidLoad() {
        super.viewDidLoad()
        hasDictationKey = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(disconnect), name: .NSExtensionHostWillResignActive, object: nil)
        center.addObserver(self, selector: #selector(connect), name: .NSExtensionHostDidBecomeActive, object: nil)

        let brand = UILabel()
        brand.text = "Sotto"
        brand.font = .preferredFont(forTextStyle: .headline)
        let waveform = UIImageView(image: UIImage(systemName: "waveform"))
        waveform.tintColor = .systemBlue
        waveform.contentMode = .scaleAspectFit
        waveform.setContentHuggingPriority(.required, for: .horizontal)
        end.configuration = .plain()
        end.configuration?.title = "End"
        end.configuration?.image = UIImage(systemName: "mic.slash")
        end.configuration?.imagePadding = 5
        let insets = NSDirectionalEdgeInsets(top: 10, leading: 8, bottom: 10, trailing: 8)
        end.configuration?.contentInsets = insets
        end.accessibilityLabel = "End session"
        end.addTarget(self, action: #selector(endSession), for: .touchUpInside)
        secondary.configuration = .plain()
        secondary.configuration?.contentInsets = insets
        secondary.addTarget(self, action: #selector(secondaryTapped), for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [waveform, brand, UIView(), secondary, end])
        header.spacing = 6
        header.alignment = .center

        message.font = .preferredFont(forTextStyle: .subheadline)
        message.textColor = .label
        message.numberOfLines = 3
        message.adjustsFontSizeToFitWidth = true
        message.minimumScaleFactor = 0.8
        message.textAlignment = .center
        message.accessibilityTraits.insert(.updatesFrequently)
        primary.addTarget(self, action: #selector(primaryTapped), for: .touchUpInside)
        primary.accessibilityIdentifier = "keyboard-primary"

        globe.configuration = .gray()
        globe.configuration?.image = UIImage(systemName: "globe")
        globe.accessibilityLabel = "Next keyboard"
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        let comma = key(",", label: "Comma") { $0.insertText(",") }
        let space = key("space", label: "Space") { $0.insertText(" ") }
        let period = key(".", label: "Period") { $0.insertText(".") }
        let backspace = key(nil, label: "Delete", image: "delete.left") { $0.deleteBackward() }
        let newline = key(nil, label: "Return", image: "return") { $0.insertText("\n") }
        let keys = UIStackView(arrangedSubviews: [globe, comma, space, period, backspace, newline])
        keys.spacing = 5
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for button in [globe, comma, period, backspace, newline] {
            let width = button.widthAnchor.constraint(equalToConstant: 44)
            width.priority = .defaultHigh
            width.isActive = true
        }

        let stack = UIStackView(arrangedSubviews: [header, message, primary, keys])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let height = view.heightAnchor.constraint(equalToConstant: 216)
        height.priority = .defaultHigh
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            height,
            stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
            header.heightAnchor.constraint(equalToConstant: 44),
            primary.heightAnchor.constraint(equalToConstant: 56),
            keys.heightAnchor.constraint(equalToConstant: 44)
        ])
        showInactive()
    }

    private func key(_ title: String?, label: String, image: String? = nil,
                     action: @escaping (UITextDocumentProxy) -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        if let image { config.image = UIImage(systemName: image) }
        config.baseBackgroundColor = .systemBackground
        config.baseForegroundColor = .label
        config.contentInsets = .zero
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            destination = nil
            action(textDocumentProxy)
        })
        button.accessibilityLabel = label
        return button
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        globe.isHidden = !needsInputModeSwitchKey
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        connect()
    }

    @objc private func connect() {
        guard visible, channel == nil else { return }
        guard hasFullAccess else {
            showInactive("Turn on Allow Full Access for Sotto in Settings → General → Keyboard → Keyboards.")
            return
        }
        do {
            let channel = try DictationChannel()
            self.channel = channel
            observer = try channel.observe { [weak self] in self?.refresh() }
            refresh()
        } catch { showInactive(error.localizedDescription) }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visible = false
        disconnect()
    }

    @objc private func disconnect() {
        observer = nil
        recorder = nil
        deadline?.cancel()
        defer { channel = nil }
        do {
            if let recordingRequest, let channel, let current = try channel.read(),
               let stop = try current.onHide(request: recordingRequest, now: Date()) {
                try channel.replace(current, with: stop)
            }
            showInactive()
        } catch { showInactive(error.localizedDescription) }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        destination = nil
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        destination = nil
    }

    private func refresh() {
        guard visible, let channel else { return }
        recorder = nil
        deadline?.cancel()
        do {
            guard let update = try channel.read() else { showInactive(); return }
            let remaining = update.expires.timeIntervalSinceNow
            guard remaining > 0 else {
                showInactive("The session expired. Start a new one in Sotto.")
                return
            }
            switch update {
            case .request(_, let action, _):
                status = nil
                configure(action == .record ? "Starting…" : "Finishing…", detail: "Waiting for Sotto", busy: true)
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(remaining)) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    self?.refresh()
                }
            case .status(let next):
                status = next
                if case .transcript(let recording, let text) = next.phase,
                   destination?.recording == recording, destination?.document == textDocumentProxy.documentIdentifier {
                    insert(text)
                    return
                }
                show(next.phase)
                lastResponse = .now
                recorder = try channel.observePresence(next.id) { [weak self] in self?.lastResponse = .now }
                deadline = Task { [weak self] in
                    while !Task.isCancelled, self?.status?.id == next.id {
                        self?.checkSession(next, channel: channel)
                        do { try await Task.sleep(for: .seconds(1)) }
                        catch { return }
                    }
                }
            }
        } catch { showInactive(error.localizedDescription) }
    }

    private func show(_ phase: DictationStatus.Phase) {
        switch phase {
        case .ready:
            recordingRequest = nil
            configure("Record", detail: "Microphone ready", symbol: "mic.fill")
        case .recording(let request, _):
            if request == recordingRequest {
                configure("Stop & Insert", detail: "Recording", symbol: "stop.fill", secondaryTitle: "Save Only")
            } else {
                configure("Recording", detail: "Recording from another keyboard window", secondaryTitle: "Save Only", busy: true)
            }
        case .transcribing:
            configure("Transcribing…", detail: "Audio saved in Sotto", busy: true)
        case .transcript:
            configure("Insert", detail: "Dictation ready. Tap Insert to use it here.", symbol: "text.cursor", secondaryTitle: "Dismiss")
        case .error(let reason):
            configure("Record", detail: reason, symbol: "mic.fill")
        }
    }

    private func checkSession(_ status: DictationStatus, channel: DictationChannel) {
        guard lastResponse.duration(to: .now) < .seconds(DictationChannel.requestLifetime) else {
            showInactive("Sotto stopped responding. Open the app to check your recording.")
            return
        }
        let seconds = Int(ceil(status.expires.timeIntervalSinceNow))
        guard seconds > 0 else { refresh(); return }
        do {
            if case .recording(let request, _) = status.phase, request == recordingRequest {
                message.text = String(format: "Recording  •  %d:%02d remaining", seconds / 60, seconds % 60)
                try channel.signalPresence(request)
            } else {
                try channel.checkStatus()
            }
        } catch { showInactive(error.localizedDescription) }
    }

    private func showInactive(_ reason: String = "In Sotto, tap the keyboard icon and start a session. Then return here.") {
        deadline?.cancel()
        status = nil
        destination = nil
        recordingRequest = nil
        recorder = nil
        configure("Dictation unavailable", detail: reason, symbol: "mic.slash")
    }

    private func configure(_ title: String, detail: String, symbol: String? = nil, secondaryTitle: String? = nil, busy: Bool = false) {
        message.text = detail
        var config = UIButton.Configuration.filled()
        config.title = title
        config.imagePadding = 9
        config.cornerStyle = .large
        config.showsActivityIndicator = busy
        if let symbol { config.image = UIImage(systemName: symbol) }
        if case .recording = status?.phase { config.baseBackgroundColor = .systemRed }
        primary.configuration = config
        primary.isEnabled = status != nil && !busy
        secondary.isHidden = secondaryTitle == nil
        secondary.configuration?.title = secondaryTitle
        end.isHidden = status == nil
    }

    @objc private func primaryTapped() {
        switch status?.phase {
        case .ready, .error:
            destination = nil
            recordingRequest = status?.id
            send(.record)
        case .recording:
            if let status {
                destination = (status.id, textDocumentProxy.documentIdentifier)
                send(.stop)
            }
        case .transcript(_, let text): insert(text)
        case .transcribing, .none: break
        }
    }

    @objc private func secondaryTapped() {
        if case .recording = status?.phase { send(.save) }
        else { send(.dismiss) }
    }

    @objc private func endSession() { send(.end) }

    private func insert(_ text: String) {
        destination = nil
        if send(.dismiss) { textDocumentProxy.insertText(text) }
    }

    @discardableResult
    private func send(_ action: DictationAction) -> Bool {
        guard let status, let channel else { return false }
        do {
            let current = DictationMessage.status(status)
            try channel.replace(current, with: current.request(action, now: Date()))
            self.status = nil
            if action != .record { recordingRequest = nil }
            refresh()
            return true
        } catch {
            showInactive(error.localizedDescription)
            return false
        }
    }
}
