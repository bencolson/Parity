import Foundation
import ParityCompanionProtocol
import ParityCore

/// Builds a serializable, end-to-end encrypted `CompanionSnapshot` from live `AppModel` state
/// for paired Parity Squawk iOS/iPadOS devices.
@MainActor
enum CompanionSnapshotBuilder {
    static func build(from model: AppModel) -> CompanionSnapshot {
        let now = Date()
        let macName = model.companion.macName
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"

        let session = buildSession(from: model)
        let cards = model.cards.map { buildCard($0, model: model) }
        let backups = model.backupStatuses.map { buildBackup($0, model: model, macName: macName) }
        let checksumSummary = buildChecksumSummary(from: model)
        let sync = buildSyncProgress(from: model)
        let timeline = model.days.map(buildTimelineDay)
        let notices = buildNotices(from: model)
        let wrapReport = buildWrapReport(from: model)

        return CompanionSnapshot(
            macID: model.companion.macID,
            macName: macName,
            appVersion: appVersion,
            generatedAt: now,
            session: session,
            cards: cards,
            backups: backups,
            checksumSummary: checksumSummary,
            sync: sync,
            timeline: timeline,
            notices: notices,
            wrapReport: wrapReport
        )
    }

    // MARK: Session

    private static func buildSession(from model: AppModel) -> CompanionSnapshot.Session? {
        guard let active = model.activeSession else { return nil }
        var cameraCounts: [String: Int] = [:]
        var lastCapture: Date?
        for day in model.days {
            if let current = lastCapture {
                if day.end > current { lastCapture = day.end }
            } else {
                lastCapture = day.end
            }
            for lane in day.lanes {
                cameraCounts[lane.label, default: 0] += lane.frames
            }
        }
        let cameras = cameraCounts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { CompanionSnapshot.Camera(name: $0.key, frames: $0.value) }
        let frameCount = model.days.reduce(0) { $0 + $1.frames }
        return CompanionSnapshot.Session(
            name: active.name,
            sessionCount: max(1, model.sessions.count),
            frameCount: frameCount,
            cameras: cameras,
            lastCaptureAt: lastCapture
        )
    }

    // MARK: Cards

    private static func buildCard(_ card: CardModel, model: AppModel) -> CompanionSnapshot.Card {
        let framesInSession = card.report.map { $0.count(.intact) + $0.count(.trashed) } ?? 0
        let detail: String = {
            if let r = card.report {
                var parts: [String] = []
                if let span = r.span {
                    parts.append("\(Fmt.day.string(from: span.lowerBound)), \(Fmt.range(span.lowerBound, span.upperBound))")
                }
                if !r.bodies.isEmpty {
                    parts.append(r.bodies.joined(separator: ", "))
                }
                if !parts.isEmpty { return parts.joined(separator: " · ") }
            }
            return Fmt.plural(card.files.count, "CR3")
        }()

        let state: CompanionSnapshot.CardState = switch card.phase {
        case .scanning(let done, let total):
            .checking(fraction: total > 0 ? Double(done) / Double(total) : nil)
        case .working(_, let done, let total):
            .checking(fraction: total > 0 ? Double(done) / Double(total) : nil)
        case .ejecting:
            .checking(fraction: nil)
        case .failed(let message):
            .needsReview(message)
        case .ready:
            if let gate = model.gate(for: card) {
                gate.isSafe ? .safeToFormat : .needsReview(gate.blockers.joined(separator: " · "))
            } else {
                .checking(fraction: nil)
            }
        }

        return CompanionSnapshot.Card(
            id: card.id,
            volumeName: card.ref.name,
            detail: detail,
            framesInSession: framesInSession,
            state: state
        )
    }

    // MARK: Backups

    private static func buildBackup(
        _ status: BackupStatus,
        model: AppModel,
        macName: String
    ) -> CompanionSnapshot.Backup {
        let vol = status.destination.volumeName
        let liveMode = status.liveSyncMode(in: model.settings.backupDestinations)
        let isClientDrive = status.liveRole(in: model.settings.backupDestinations) == .client
        let clientHandoverReady = isClientDrive ? model.clientHandoverStatuses[status.id]?.isReady : nil
        let mode: CompanionSnapshot.BackupMode = liveMode == .sync ? .sync : .verifyOnly
        let heldPlan = model.pendingBackupPlans[status.id]
        let isWorking = status.isChecking || model.isDestinationWorking(status.id)
        let freeBytes = status.spaceStatus.map { Int64(clamping: $0.availableBytes) }
        let capacityBytes = status.spaceStatus.map { Int64(clamping: $0.totalBytes) }

        let (health, detail, issue) = classifyBackup(
            status: status,
            heldPlan: heldPlan,
            isWorking: isWorking,
            macName: macName,
            model: model
        )

        return CompanionSnapshot.Backup(
            id: status.id,
            volumeName: vol,
            mode: mode,
            health: health,
            detail: detail,
            freeBytes: freeBytes,
            capacityBytes: capacityBytes,
            lastVerifiedAt: status.lastHashVerifiedAt,
            isOnSessionDrive: status.isOnSessionDrive,
            isClientDrive: isClientDrive,
            clientHandoverReady: clientHandoverReady,
            issue: issue
        )
    }

    private static func classifyBackup(
        status: BackupStatus,
        heldPlan: BackupSyncPlan?,
        isWorking: Bool,
        macName: String,
        model: AppModel
    ) -> (CompanionSnapshot.BackupHealth, String, CompanionSnapshot.Issue?) {
        let vol = status.destination.volumeName

        if !status.isConnected {
            switch status.unavailableReason {
            case .folderMissing:
                return (
                    .problem,
                    "Backup folder missing",
                    CompanionSnapshot.Issue(
                        title: "Backup folder missing",
                        explanation: "The drive \(vol) is mounted, but the backup session folder at \(status.destination.backupURL.lastPathComponent) was moved or deleted.",
                        consequence: "\(vol) is not receiving backups until the folder is recreated or relocated.",
                        stepsOnMac: [
                            "Open Parity from the menu bar on \(macName).",
                            "Click the warning on \(vol).",
                            "Choose Recreate & Sync or Relocate to point Parity at the moved folder."
                        ]
                    )
                )
            case .volumeUUIDMismatch:
                return (
                    .problem,
                    "Different drive mounted",
                    CompanionSnapshot.Issue(
                        title: "Different drive mounted",
                        explanation: "Another volume named \(vol) is mounted, but its volume UUID doesn’t match the original backup drive.",
                        consequence: "Parity stopped to avoid writing into the wrong drive.",
                        stepsOnMac: [
                            "Reconnect the original \(vol) drive to \(macName).",
                            "Or, if you intentionally reformatted or replaced it, open Parity on \(macName) and click the warning on \(vol) to rebind."
                        ]
                    )
                )
            case .driveNotConnected, nil:
                return (.notConnected, "Not connected", nil)
            }
        }

        if status.isWholeDrive {
            return (
                .problem,
                "Whole drive selected",
                CompanionSnapshot.Issue(
                    title: "Whole drive selected",
                    explanation: "This backup points to the root of \(vol) instead of a session folder, so Parity refuses to sync to it.",
                    consequence: "Nothing is being synced to \(vol).",
                    stepsOnMac: [
                        "Open Parity on \(macName) and click the warning on \(vol).",
                        "Move or re-add the backup into a dedicated folder for this session."
                    ]
                )
            )
        }

        if let plan = heldPlan, let preflight = plan.preflightIssue {
            return (
                .problem,
                preflight.message,
                CompanionSnapshot.Issue(
                    title: "Backup blocked",
                    explanation: preflight.message,
                    consequence: "\(vol) isn’t being updated until this is resolved.",
                    stepsOnMac: [
                        "Open Parity on \(macName).",
                        "Review the preflight issue on \(vol) and resolve it before syncing."
                    ]
                )
            )
        }

        if let plan = heldPlan, plan.requiresConfirmation {
            let reasonLines = plan.holdReasons.map { $0.description(archiveRemovedFiles: plan.policy.archiveRemovedFiles) }
            let examples: [String] = {
                let backupOnly = plan.backupOnlyCaptureArchives.map(\.archiveRelativePath)
                    + plan.backupOnlyCaptureOverwrites.map(\.relativePath)
                if !backupOnly.isEmpty { return Array(backupOnly.prefix(6)) }
                let archives = plan.archives.map(\.archiveRelativePath)
                if !archives.isEmpty { return Array(archives.prefix(6)) }
                return Array(plan.nonDatabaseOverwrites.prefix(6).map(\.relativePath))
            }()
            var steps = [
                "Open Parity from the menu bar on \(macName).",
                "Open Trial Sync for \(vol) to inspect the exact files."
            ]
            if plan.requiresBackupOnlyConfirmation {
                steps.append("Copy backup-only captures back to the master session before approving any sync.")
            } else {
                steps.append("Approve the reviewed plan in Trial Sync if the changes are expected.")
            }
            return (
                .held,
                "Held for review on Mac",
                CompanionSnapshot.Issue(
                    title: "Safety Hold",
                    explanation: reasonLines.joined(separator: " "),
                    consequence: "New captures still back up to \(vol); overwrites, moves, and removals wait for review on \(macName). Safety Holds can never be approved from a phone.",
                    stepsOnMac: steps,
                    examples: examples
                )
            )
        }

        if status.hasBackupOnlyCaptures {
            let count = status.backupOnlyCount
            let examples = Array(status.backupOnlyCaptures.prefix(6).map(\.relativePath))
            return (
                .held,
                "\(Fmt.plural(count, "capture")) only on backup",
                CompanionSnapshot.Issue(
                    title: "Backup-only captures",
                    explanation: "\(Fmt.plural(count, "camera capture exists", "camera captures exist")) on \(vol) with no copy in the master session.",
                    consequence: "Parity holds syncing to \(vol) so those frames aren’t archived away before you inspect them.",
                    stepsOnMac: [
                        "Open Parity from the menu bar on \(macName).",
                        "Click Copy to Master on the \(vol) banner to recover those frames first."
                    ],
                    examples: examples
                )
            )
        }

        if status.driveFailing {
            return (
                .problem,
                "Repeated I/O errors — drive may be failing",
                CompanionSnapshot.Issue(
                    title: "Drive may be failing",
                    explanation: "\(vol) hit repeated I/O errors while staying mounted, so Parity stopped early instead of hammering the drive.",
                    consequence: "Backups and verification on \(vol) stopped early.",
                    stepsOnMac: [
                        "Check cables, hub, and Disk Utility First Aid for \(vol) on \(macName).",
                        "Swap to another backup drive if I/O errors keep occurring."
                    ]
                )
            )
        }

        if status.damagedCount > 0 || status.checksumMismatchCount > 0 || status.hashReadErrorCount > 0 {
            var parts: [String] = []
            if status.damagedCount > 0 { parts.append("\(Fmt.plural(status.damagedCount, "damaged CR3"))") }
            if status.checksumMismatchCount > 0 { parts.append("\(Fmt.plural(status.checksumMismatchCount, "checksum mismatch", "checksum mismatches"))") }
            if status.hashReadErrorCount > 0 { parts.append("\(Fmt.plural(status.hashReadErrorCount, "unreadable file"))") }
            let detail = parts.joined(separator: " · ")
            return (
                .problem,
                detail,
                CompanionSnapshot.Issue(
                    title: "Backup integrity problem",
                    explanation: "\(vol) reported \(detail).",
                    consequence: "One or more backup copies don’t match the master session byte-for-byte.",
                    stepsOnMac: [
                        "Open Parity on \(macName).",
                        "Run Back Up Now (for Sync drives) or re-copy the affected files and verify checksums again."
                    ],
                    examples: Array(status.fileMismatchPaths.prefix(6))
                )
            )
        }

        if let plan = heldPlan, !plan.deferredForRegularBackup.isEmpty {
            let count = plan.deferredForRegularBackup.count
            let waiting = plan.waitingOnRegularBackups.isEmpty
                ? "the regular backup"
                : plan.waitingOnRegularBackups.joined(separator: ", ")
            return (
                .behind,
                "Waiting on \(waiting) (\(Fmt.plural(count, "change")))",
                CompanionSnapshot.Issue(
                    title: "Waiting on regular backup",
                    explanation: "\(Fmt.plural(count, "removal or replacement")) on client drive \(vol) is held until \(waiting) has a verified copy.",
                    consequence: "New files still copy to \(vol); deletions and overwrites wait until \(waiting) catches up.",
                    stepsOnMac: [
                        "Connect \(waiting) to \(macName).",
                        "Run Back Up Now in Parity so \(waiting) archives and verifies the current session, then sync \(vol) again."
                    ],
                    examples: Array(plan.deferredForRegularBackup.prefix(6).map(\.relativePath))
                )
            )
        }

        if status.isCriticalSpace, let space = status.spaceStatus {
            return (
                .problem,
                space.warningText ?? "Critically low space",
                CompanionSnapshot.Issue(
                    title: "Drive nearly full",
                    explanation: "\(vol) has only \(space.formattedAvailable) free.",
                    consequence: "Backups to \(vol) may fail until space is freed or a fresh drive is connected.",
                    stepsOnMac: [
                        "Open Parity on \(macName) and click the low-space warning on \(vol).",
                        "Free space on \(vol) or add a new backup drive."
                    ]
                )
            )
        }

        if isWorking {
            if let prog = model.backupSyncProgressByDestination[status.id] {
                return (.working, prog.phase, nil)
            }
            if model.backupVerifyProgress?.destinationID == status.id {
                return (.working, "Comparing checksums", nil)
            }
            return (.working, "Checking…", nil)
        }

        if status.missingCount > 0 || status.fileMissingCount > 0 || status.fileOutOfDateCount > 0 {
            var parts: [String] = []
            if status.missingCount > 0 { parts.append("\(Fmt.plural(status.missingCount, "frame")) not copied") }
            if status.fileMissingCount > 0 { parts.append("\(Fmt.plural(status.fileMissingCount, "other file")) missing") }
            if status.fileOutOfDateCount > 0 { parts.append("\(Fmt.plural(status.fileOutOfDateCount, "other file")) out of date") }
            return (.behind, parts.joined(separator: " · "), nil)
        }

        if status.checksumPendingCount > 0 {
            let text = "\(status.matchedCount.formatted()) CR3 · \(Fmt.plural(status.checksumPendingCount, "checksum")) pending"
            return (.behind, text, nil)
        }

        if status.isLowSpace, let space = status.spaceStatus {
            return (
                .behind,
                space.warningText ?? "Low space",
                CompanionSnapshot.Issue(
                    title: "Low drive space",
                    explanation: "\(vol) has \(space.formattedAvailable) free.",
                    consequence: "Consider swapping drives or clearing old _Parity archives before wrap.",
                    stepsOnMac: [
                        "Open Parity on \(macName) and click the space warning on \(vol) to review free space."
                    ]
                )
            )
        }

        var parts = ["\(status.matchedCount.formatted()) CR3"]
        if status.isHashVerified {
            parts.append("checksums match")
        } else if status.primaryCR3Count == 0 {
            parts.append("up to date")
        }
        if let verifiedAt = status.lastHashVerifiedAt {
            parts.append(Fmt.relative(verifiedAt))
        }
        return (.verified, parts.joined(separator: " · "), nil)
    }

    // MARK: Checksums & Progress

    private static func buildChecksumSummary(from model: AppModel) -> CompanionStatusLine? {
        guard let result = model.backupVerifyResult else { return nil }
        let tone: CompanionTone = switch result.kind {
        case .matched: .ok
        case .paused: .warning
        case .mismatched, .unreadable, .damaged: .problem
        }
        return CompanionStatusLine(result.text, tone: tone)
    }

    private static func buildSyncProgress(from model: AppModel) -> CompanionSnapshot.SyncProgress? {
        if let progress = model.backupSyncProgressByDestination.values
            .sorted(by: { $0.volumeName < $1.volumeName })
            .first {
            let fraction: Double
            if progress.bytesTotal > 0 {
                fraction = Double(progress.bytesDone) / Double(progress.bytesTotal)
            } else if progress.filesTotal > 0 {
                fraction = Double(progress.filesDone) / Double(progress.filesTotal)
            } else {
                fraction = 0
            }
            let phase = model.isBackgroundBackupRunning
                ? "Background backup · \(progress.phase)"
                : progress.phase
            return CompanionSnapshot.SyncProgress(
                volumeName: progress.volumeName,
                phase: phase,
                fraction: min(1, max(0, fraction)),
                filesDone: progress.filesDone,
                filesTotal: progress.filesTotal,
                bytesPerSecond: progress.bytesPerSecond,
                secondsRemaining: progress.estimatedSecondsRemaining,
                isPaused: model.backupSyncPaused
            )
        }
        if let vp = model.backupVerifyProgress {
            let fraction = vp.total > 0 ? Double(vp.done) / Double(vp.total) : 0
            return CompanionSnapshot.SyncProgress(
                volumeName: vp.volumeName,
                phase: "Comparing checksums",
                fraction: min(1, max(0, fraction)),
                filesDone: vp.done,
                filesTotal: vp.total,
                isPaused: false
            )
        }
        return nil
    }

    // MARK: Timeline

    private static func buildTimelineDay(_ day: DayTimeline) -> CompanionSnapshot.TimelineDay {
        let cameras = day.lanes.map { lane in
            let verified = max(0, lane.frames - lane.unseen - lane.proxies)
            let checksumOK = lane.backupCounts[.checksumVerified] ?? 0
            let copied = (lane.backupCounts[.copied] ?? 0) + (lane.backupCounts[.notOnEveryDrive] ?? 0)
            let notCopied = (lane.backupCounts[.notCopied] ?? 0) + (lane.backupCounts[.problem] ?? 0)
            return CompanionSnapshot.TimelineCamera(
                name: lane.label,
                verified: verified,
                unchecked: lane.unseen,
                incomplete: lane.proxies,
                checksumOK: checksumOK,
                copied: copied,
                notCopied: notCopied
            )
        }
        let status: CompanionStatusLine = {
            if day.proxies > 0 {
                return CompanionStatusLine("\(Fmt.plural(day.proxies, "incomplete transfer"))", tone: .problem)
            }
            if day.unseen > 0 {
                return CompanionStatusLine("\(Fmt.plural(day.unseen, "frame")) not yet checked against card", tone: .warning)
            }
            return CompanionStatusLine("All \(day.frames.formatted()) frames verified", tone: .ok)
        }()
        return CompanionSnapshot.TimelineDay(
            label: Fmt.day.string(from: day.day),
            frames: day.frames,
            firstCapture: day.start,
            lastCapture: day.end,
            cameras: cameras,
            status: status
        )
    }

    // MARK: Notices & Wrap Report

    private static func buildNotices(from model: AppModel) -> [CompanionSnapshot.Notice] {
        var out: [CompanionSnapshot.Notice] = []
        if let alert = model.wrongSessionAlert {
            out.append(.init(
                id: "wrong-session",
                tone: .problem,
                text: "Capture One opened backup session \"\(alert.openedSession.name)\" on \(alert.volumeName). Switch back to the master session on the Mac."
            ))
        }
        let stubs = model.settledStubs
        if !stubs.isEmpty {
            out.append(.init(
                id: "settled-stubs",
                tone: .problem,
                text: "\(Fmt.plural(stubs.count, "incomplete transfer")) waiting for card recovery."
            ))
        }
        if let primary = model.primarySpaceWarning {
            out.append(.init(
                id: "primary-space",
                tone: primary.status.severity == .critical ? .problem : .warning,
                text: "Session drive \(primary.volumeName): \(primary.status.warningText ?? "low space")."
            ))
        }
        if model.settings.detectDroppedFrames, !model.gaps.isEmpty {
            out.append(.init(
                id: "dropped-frames",
                tone: .warning,
                text: "\(Fmt.plural(model.gaps.count, "shot counter gap")) detected."
            ))
        }
        if let notice = model.backupSyncNotice, model.backupSyncNoticeIsWarning {
            out.append(.init(id: "backup-notice", tone: .warning, text: notice))
        }
        return out
    }

    private static func buildWrapReport(from model: AppModel) -> String? {
        guard let project = model.project, model.canCopyWrapNotes else { return nil }
        return WrapNotes.format(
            project: project,
            days: model.days,
            gaps: model.settings.detectDroppedFrames ? model.gaps : [],
            resolutions: model.resolutions,
            backups: model.backupStatuses,
            clientHandoverStatuses: model.clientHandoverStatuses,
            proxyGracePeriod: model.settings.proxyGracePeriod
        )
    }
}
