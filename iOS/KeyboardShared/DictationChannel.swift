import Foundation
#if os(iOS)
import Security
import notify
#endif

/// A new ID for every screen makes each command specific to what the user tapped.
struct DictationStatus: Codable, Equatable, Sendable {
    enum Phase: Codable, Equatable, Sendable {
        case ready
        case recording(request: UUID, started: Date)
        case transcribing
        case transcript(recording: UUID, text: String)
        case error(String)
    }

    let id: UUID
    let phase: Phase
    let expires: Date

    func accepts(_ action: DictationAction) -> Bool {
        switch (phase, action) {
        case (_, .end), (.ready, .record), (.error, .record),
             (.recording, .stop), (.recording, .save),
             (.transcript, .dismiss):
            return true
        default:
            return false
        }
    }
}

enum DictationAction: String, Codable, Sendable {
    case record, stop, save, dismiss, end
}

enum DictationMessage: Equatable, Codable, Sendable {
    case status(DictationStatus)
    case request(id: UUID, action: DictationAction, expires: Date)

    var expires: Date {
        switch self {
        case .status(let status): status.expires
        case .request(_, _, let expires): expires
        }
    }

    // Change the Keychain account on each transition. Matching the previous
    // account makes claiming a result or acting on a stale screen atomic.
    var account: String {
        switch self {
        case .status(let status): status.id.uuidString
        case .request(let id, let action, _): "\(id).\(action.rawValue)"
        }
    }

    func request(_ action: DictationAction, now: Date) throws -> Self {
        guard case .status(let status) = self, status.expires > now, status.accepts(action) else {
            throw DictationChannel.Failure("This dictation action is no longer available.")
        }
        return .request(id: status.id, action: action, expires: min(status.expires, now.addingTimeInterval(DictationChannel.requestLifetime)))
    }

    func action(for status: DictationStatus, now: Date) throws -> DictationAction? {
        guard case .request(let id, let action, let expires) = self else { return nil }
        guard id == status.id, status.accepts(action), expires > now, expires <= status.expires else {
            throw DictationChannel.Failure("The keyboard request expired or changed. Start a new session.")
        }
        return action
    }

    // The keyboard can disappear between tapping Record and the first audio buffer.
    // Withdraw that tap, or keep the clip locally if the app has already started.
    func onHide(request: UUID, now: Date) throws -> Self? {
        switch self {
        case .request(request, .record, let expires) where expires > now:
            return .request(id: request, action: .end, expires: expires)
        case .status(let status):
            guard case .recording(request, _) = status.phase, status.expires > now else { return nil }
            return try self.request(.save, now: now)
        default:
            return nil
        }
    }
}

struct DictationChannel: Sendable {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    // A dead or suspended app must not act on an old tap after it returns.
    static let requestLifetime: TimeInterval = 5

    #if os(iOS)
    private let group: String
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "Sotto.Keyboard",
         kSecAttrAccessGroup as String: group]
    }

    init() throws {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "SottoDictationGroup") as? String,
              !group.isEmpty else { throw Failure("The keyboard’s Keychain group is missing.") }
        self.group = group
    }

    func read() throws -> DictationMessage? {
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let code = SecItemCopyMatching(search as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = result as? Data else { throw failure(code) }
        return try JSONDecoder().decode(DictationMessage.self, from: data)
    }

    func clear() throws {
        let code = SecItemDelete(query as CFDictionary)
        if code == errSecItemNotFound { return }
        guard code == errSecSuccess else { throw failure(code) }
        try signal(group)
    }

    func replace(_ previous: DictationMessage?, with next: DictationMessage) throws {
        let values = [kSecAttrAccount as String: next.account as Any, kSecValueData as String: try JSONEncoder().encode(next)]
        let code: OSStatus
        if let previous {
            var search = query
            search[kSecAttrAccount as String] = previous.account
            code = SecItemUpdate(search as CFDictionary, values as CFDictionary)
            if code == errSecItemNotFound { throw Failure("Dictation changed. Check the current session and try again.") }
        } else {
            var item = query
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            item.merge(values) { _, value in value }
            code = SecItemAdd(item as CFDictionary, nil)
        }
        guard code == errSecSuccess else { throw failure(code) }
        try signal(group)
    }

    private func failure(_ code: OSStatus) -> Failure {
        Failure("Cannot share dictation with the keyboard (Keychain \(code)). Check signing for both targets.")
    }

    // The notification only wakes the other process. All data and authority
    // come from the private item, never the system-wide notification.
    private func signal(_ name: String) throws {
        guard notify_post(name) == NOTIFY_STATUS_OK else { throw Failure("Couldn’t notify the keyboard or app.") }
    }

    final class Observation {
        private var token: Int32 = NOTIFY_TOKEN_INVALID
        init(group: String, changed: @escaping @MainActor @Sendable () -> Void) throws {
            let code = notify_register_dispatch(group, &token, .main) { _ in
                MainActor.assumeIsolated { changed() }
            }
            guard code == NOTIFY_STATUS_OK else { throw Failure("Couldn’t observe keyboard dictation (\(code)).") }
        }

        deinit { if token != NOTIFY_TOKEN_INVALID { notify_cancel(token) } }
    }

    func observe(_ changed: @escaping @MainActor @Sendable () -> Void) throws -> Observation {
        try Observation(group: group, changed: changed)
    }

    // iOS can kill either process without a lifecycle callback. A status check
    // can ask for a reply, but only the recording owner's signal renews capture.
    func observeStatusChecks(_ check: @escaping @MainActor @Sendable () -> Void) throws -> Observation {
        try Observation(group: "\(group).check", changed: check)
    }

    func checkStatus() throws {
        try signal("\(group).check")
    }

    func observePresence(_ id: UUID, changed: @escaping @MainActor @Sendable () -> Void) throws -> Observation {
        try Observation(group: "\(group).\(id)", changed: changed)
    }

    func signalPresence(_ id: UUID) throws {
        try signal("\(group).\(id)")
    }
    #endif
}
