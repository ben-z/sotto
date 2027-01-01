import Foundation
import Testing
@testable import KeyboardShared

@Suite struct DictationChannelTests {
    private let now = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test func bothSidesRequireAnActionForTheDisplayedState() throws {
        let cases: [(DictationStatus.Phase, [DictationAction])] = [
            (.ready, [.record, .end]),
            (.recording(request: UUID(), started: now), [.stop, .save, .end]),
            (.transcribing, [.end]),
            (.transcript(recording: UUID(), text: "Bonjour"), [.dismiss, .end]),
            (.error("No audio"), [.record, .end]),
        ]
        let deadline = now.addingTimeInterval(DictationChannel.requestLifetime)
        for (phase, allowed) in cases {
            let status = DictationStatus(id: UUID(), phase: phase, expires: now.addingTimeInterval(60))
            let screen = DictationMessage.status(status)
            #expect(try screen.action(for: status, now: now) == nil)
            for action in [DictationAction.record, .stop, .save, .dismiss, .end] {
                let command = DictationMessage.request(id: status.id, action: action, expires: deadline)
                if allowed.contains(action) {
                    #expect(try screen.request(action, now: now) == command)
                    #expect(try command.action(for: status, now: now) == action)
                    #expect(screen.account != command.account)
                } else {
                    #expect(throws: DictationChannel.Failure.self) { try screen.request(action, now: now) }
                    #expect(throws: DictationChannel.Failure.self) { try command.action(for: status, now: now) }
                }
            }
        }
    }

    @Test func aTapCannotOutliveItsScreenOrAffectANewSession() throws {
        let expiry = now.addingTimeInterval(1)
        let old = DictationStatus(id: UUID(), phase: .ready, expires: expiry)
        let current = DictationStatus(id: UUID(), phase: .ready, expires: expiry)
        let request = try DictationMessage.status(old).request(.record, now: now)
        #expect(request.expires == expiry)
        #expect(throws: DictationChannel.Failure.self) { try DictationMessage.status(old).request(.record, now: expiry) }
        #expect(throws: DictationChannel.Failure.self) { try request.action(for: old, now: expiry) }
        #expect(throws: DictationChannel.Failure.self) { try request.action(for: current, now: now) }
        let late = DictationMessage.request(id: current.id, action: .record, expires: expiry.addingTimeInterval(60))
        #expect(throws: DictationChannel.Failure.self) { try late.action(for: current, now: now) }
    }

    @Test func hidingTheKeyboardWithdrawsAPendingStartOrSavesOnlyItsOwnClip() throws {
        let expiry = now.addingTimeInterval(60)
        let ready = DictationStatus(id: UUID(), phase: .ready, expires: expiry)
        let start = try DictationMessage.status(ready).request(.record, now: now)
        let cancel = try #require(try start.onHide(request: ready.id, now: now))
        #expect(try cancel.action(for: ready, now: now) == .end)
        #expect(cancel.account != start.account)
        #expect(try start.onHide(request: UUID(), now: now) == nil)
        #expect(try start.onHide(request: ready.id, now: start.expires) == nil)

        let recording = DictationStatus(id: UUID(), phase: .recording(request: ready.id, started: now), expires: expiry)
        let active = DictationMessage.status(recording)
        let save = try #require(try active.onHide(request: ready.id, now: now))
        #expect(try save.action(for: recording, now: now) == .save)
        #expect(try active.onHide(request: UUID(), now: now) == nil)
        #expect(try active.onHide(request: ready.id, now: expiry) == nil)
        let stop = try active.request(.stop, now: now)
        #expect(try stop.onHide(request: ready.id, now: now) == nil)
    }

    @Test func claimingATranscriptRemovesItsTextAndChangesTheKeychainAccount() throws {
        let status = DictationStatus(id: UUID(), phase: .transcript(recording: UUID(), text: "Private text"),
                                     expires: now.addingTimeInterval(60))
        let screen = DictationMessage.status(status)
        let data = try JSONEncoder().encode(screen)
        let result = try JSONDecoder().decode(DictationMessage.self, from: data)
        #expect(result == screen)
        let claim = try result.request(.dismiss, now: now)
        #expect(claim.account != screen.account)
        #expect(try JSONEncoder().encode(claim).range(of: Data("Private text".utf8)) == nil)
        #expect(throws: DictationChannel.Failure.self) { try claim.request(.dismiss, now: now) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(DictationMessage.self, from: Data("{".utf8)) }
    }
}
