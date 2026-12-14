import Foundation
import Testing
@testable import ParityCore

@Suite("Clock notices")
struct ClockNoticeTests {
    private func clock(_ offset: Double) -> BodyClock {
        BodyClock(body: "SN123", label: "EOS R5", offset: offset, samples: 20, spread: 10)
    }

    @Test func dismissalHoldsUntilTheClockChanges() {
        let behind = clock(-7_380) // 2 h 3 min behind
        #expect(!behind.staysDismissed(dismissedOffset: nil))
        #expect(behind.staysDismissed(dismissedOffset: -7_380))
        #expect(clock(-7_420).staysDismissed(dismissedOffset: -7_380)) // latency wobble
        #expect(!clock(-7_380 + 600).staysDismissed(dismissedOffset: -7_380)) // clock re-set by 10 min
        #expect(!clock(150).staysDismissed(dismissedOffset: -150)) // flipped from behind to ahead
    }

    @Test func dismissalsArePerSessionAndPersist() throws {
        let tmp = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try IndexStore(directory: tmp)
        store.dismissClockNotice(body: "SN123", offset: -7_380, sessionIDs: ["/Shoot A"])
        #expect(store.clockDismissals(sessionIDs: ["/Shoot A"]) == ["SN123": -7_380])
        #expect(store.clockDismissals(sessionIDs: ["/Shoot B"]).isEmpty) // a new session shows it again

        let reopened = try IndexStore(directory: tmp)
        #expect(reopened.clockDismissals(sessionIDs: ["/Shoot A", "/Shoot B"]) == ["SN123": -7_380])
        reopened.restoreClockNotices(sessionIDs: ["/Shoot A"])
        #expect(reopened.clockDismissals(sessionIDs: ["/Shoot A"]).isEmpty)
        #expect(try IndexStore(directory: tmp).clockDismissals(sessionIDs: ["/Shoot A"]).isEmpty)
    }
}
