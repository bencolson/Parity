import Foundation
import ParityCompanionProtocol

/// Two made-up Macs for trying the app before pairing (and for App Review). Generic names only.
enum DemoMacs {
    static let cartA = UUID(uuidString: "5A1C0000-0000-4000-8000-00000000000A")!
    static let cartB = UUID(uuidString: "5A1C0000-0000-4000-8000-00000000000B")!

    static var macs: [PairedMac] {
        [
            PairedMac(id: cartA, name: "Cart A", role: .controller, relayHost: nil, pairedAt: Date(), isDemo: true),
            PairedMac(id: cartB, name: "Cart B", role: .viewer, relayHost: nil, pairedAt: Date(), isDemo: true),
        ]
    }

    static let session = "2027-01-14_Studio_Lookbook"
    static let cameras = ["EOS R5m2 #4821", "EOS R5m2 #7104"]

    /// Cart A: a calm day. Two drives verified; the shuttle drive is held for review on the Mac.
    static func cartASnapshot(now: Date, sync: CompanionSnapshot.SyncProgress?) -> CompanionSnapshot {
        let frames = 1_482
        let start = Calendar.current.date(bySettingHour: 9, minute: 15, second: 0, of: now) ?? now
        let end = Calendar.current.date(bySettingHour: 16, minute: 5, second: 0, of: now) ?? now
        let working = sync != nil
        let verifiedAgo = Format.ago(now.addingTimeInterval(-131), now: now)
        return CompanionSnapshot(
            macID: cartA, macName: "Cart A", appVersion: "0.7.0", generatedAt: now,
            session: .init(name: session, frameCount: frames,
                           cameras: [.init(name: cameras[0], frames: 804), .init(name: cameras[1], frames: 678)],
                           lastCaptureAt: end),
            cards: [
                .init(id: "card", volumeName: "EOS_DIGITAL", detail: "Today, 13:20–16:05 · \(cameras[0])",
                      framesInSession: 312, state: .safeToFormat),
            ],
            backups: [
                .init(id: "a", volumeName: "Cart_A", mode: .sync, health: working ? .working : .verified,
                      detail: working ? "Backing up now" : "1,482 CR3 · checksums match · \(verifiedAgo)",
                      freeBytes: 1_210_000_000_000, capacityBytes: 2_000_000_000_000, lastVerifiedAt: now.addingTimeInterval(-131)),
                .init(id: "b", volumeName: "Cart_B", mode: .sync, health: working ? .working : .verified,
                      detail: working ? "Waiting to back up" : "1,482 CR3 · checksums match · \(verifiedAgo)",
                      freeBytes: 860_000_000_000, capacityBytes: 2_000_000_000_000, lastVerifiedAt: now.addingTimeInterval(-131)),
                .init(id: "s", volumeName: "Shuttle", mode: .sync, health: .held,
                      detail: "Held for review: 214 files would move to _Parity",
                      freeBytes: 312_000_000_000, capacityBytes: 1_000_000_000_000,
                      issue: .init(
                          title: "Held for review",
                          explanation: "Shuttle has 214 files that aren't in the session any more. Syncing would move them into _Parity on the drive. That's more than Parity moves without asking, so it stopped before changing anything.",
                          consequence: "Shuttle isn't being backed up until this is reviewed. Cart_A and Cart_B are carrying on as normal.",
                          stepsOnMac: [
                              "Open Parity from the menu bar.",
                              "Click Trial Sync… next to Shuttle in Backups.",
                              "Check the files under Archives. If they were removed from the session on purpose, click Approve & Run Sync.",
                              "If they shouldn't have gone, put them back in the session first, then sync again.",
                          ],
                          examples: ["Capture/Selects/A_0412.CR3", "Capture/Selects/A_0413.CR3", "Capture/Selects/A_0418.CR3"]
                      )),
            ],
            checksumSummary: working ? .init("Backing up", tone: .info) : .init("All 2,964 checksums match", tone: .ok),
            sync: sync,
            timeline: [
                .init(label: "Today", frames: frames, firstCapture: start, lastCapture: end, cameras: [
                    .init(name: cameras[0], verified: 804, unchecked: 0, incomplete: 0, checksumOK: 804, copied: 0, notCopied: 0),
                    .init(name: cameras[1], verified: 640, unchecked: 38, incomplete: 0, checksumOK: 678, copied: 0, notCopied: 0),
                ], status: .init("Verified", tone: .ok)),
            ],
            notices: [
                .init(id: "hold", tone: .warning, text: "Shuttle is held for review on the Mac: 214 files would move to _Parity."),
            ],
            wrapReport: wrapReport(mac: "Cart A", frames: frames, backups: [
                "Cart_A: 1,482/1,482 intact (xxHash64 verified)",
                "Cart_B: 1,482/1,482 intact (xxHash64 verified)",
                "Shuttle: held for review on the Mac",
            ], now: now)
        )
    }

    /// Cart B: mid-backup, with a dropped frame to look at. Paired as a Viewer.
    static func cartBSnapshot(now: Date, fraction: Double) -> CompanionSnapshot {
        let frames = 2_316
        let total = 2_316
        let done = Int(Double(total) * fraction)
        return CompanionSnapshot(
            macID: cartB, macName: "Cart B", appVersion: "0.7.0", generatedAt: now,
            session: .init(name: "2027-01-14_Location_Day2", frameCount: frames,
                           cameras: [.init(name: "EOS R5m2 #2290", frames: frames)], lastCaptureAt: now.addingTimeInterval(-40)),
            backups: [
                .init(id: "r", volumeName: "RAID_Field", mode: .sync, health: .working, detail: "Backing up now",
                      freeBytes: 5_400_000_000_000, capacityBytes: 8_000_000_000_000),
                .init(id: "t", volumeName: "Travel_SSD", mode: .verifyOnly, health: .behind,
                      detail: "2,188 of 2,316 CR3 copied · 128 not copied yet",
                      freeBytes: 96_000_000_000, capacityBytes: 2_000_000_000_000),
            ],
            checksumSummary: .init("Comparing checksums after the copy", tone: .info),
            sync: .init(volumeName: "RAID_Field", phase: "Copying files", fraction: fraction, filesDone: done, filesTotal: total,
                        bytesPerSecond: 612_000_000, secondsRemaining: Double(total - done) * 0.06),
            timeline: [
                .init(label: "Today", frames: frames, cameras: [
                    .init(name: "EOS R5m2 #2290", verified: 2_140, unchecked: 175, incomplete: 1,
                          checksumOK: 2_000, copied: 188, notCopied: 128),
                ], status: .init("1 incomplete", tone: .problem)),
            ],
            notices: [
                .init(id: "gap", tone: .warning, text: "1 dropped frame on EOS R5m2 #2290: 2_0418 is missing between 2_0417 and 2_0419."),
                .init(id: "stub", tone: .problem, text: "1 incomplete RAW from wireless tethering. Repair it from the card on the Mac."),
            ],
            wrapReport: wrapReport(mac: "Cart B", frames: frames, backups: [
                "RAID_Field: backing up",
                "Travel_SSD: 2,188/2,316 intact (128 missing)",
            ], now: now)
        )
    }

    static func wrapReport(mac: String, frames: Int, backups: [String], now: Date) -> String {
        """
        Parity wrap report — \(mac)
        \(now.formatted(date: .abbreviated, time: .shortened))

        Session: \(mac == "Cart A" ? session : "2027-01-14_Location_Day2")
        Frames: \(frames.formatted()) total · all verified on cards
        Dropped frames: \(mac == "Cart A" ? "none" : "1 (2_0418)")

        Backups (CR3):
        \(backups.map { "  • " + $0 }.joined(separator: "\n"))
        """
    }
}
