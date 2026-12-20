import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerDeviceHandoffTests {
    /// Patch `patchId` on its schedule of 0.5 U/h, released 3 h ago at record 15 and taken back 2 h ago, the take's window
    /// ending at record 20 - every record read - and this controller in touch with it last `lastContactAgo` ago
    func heldState(lastContactAgo: TimeInterval = 30 * MedtrumManagerTestCase.minute) -> MedtrumPumpState {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        state.sessionStartSequence = 0
        state.patchUTCOffset = 0
        alignPatchClock(state, patchTime: Self.loanPatchNow)
        state.releasedAt = Date.now.addingTimeInterval(-3 * Self.hour)
        state.releasedAtSequence = 15
        state.controlTakenAt = Date.now.addingTimeInterval(-2 * Self.hour)
        state.controlTakenAtSequence = 20
        state.lastContactAt = Date.now.addingTimeInterval(-lastContactAgo)
        return state
    }

    /// The first status of a new link - the connect's - carrying what the notification `hex` carries
    func firstStatusOfLink(_ hex: String) {
        link.deliverFullStatus(notification: hex, duringReconnect: true)
        settle()
    }

    /// A notification naming `sequence` the newest record the patch has written
    func newestRecordNotification(_ sequence: Int) -> String {
        "200001" + (UInt64(sequence).toData(length: 2) + (Self.patchId & 0xFFFF).toData(length: 2)).hexEncodedString()
    }

    /// A notification of a temp basal of `rate` running since `start` on the patch clock
    func tempBasalNotification(since start: Date, rate: Double, sequence: Int = 20) -> String {
        PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: sequence, patchId: Self.patchId, start: start, rate: rate)
    }

    /// A notification of a temp basal of `rate` running since `start` on the patch clock, naming `newestRecord` the newest
    /// record: the basal field, then the storage field
    func tempBasalAndNewestRecordNotification(since start: Date, rate: Double, newestRecord: Int) -> String {
        let basalFields = String(tempBasalNotification(since: start, rate: rate, sequence: newestRecord).dropFirst(6))
        let storage = UInt64(newestRecord).toData(length: 2) + (Self.patchId & 0xFFFF).toData(length: 2)
        return "200801" + basalFields + storage.hexEncodedString()
    }

    func commandScheduleWrite() -> Error? {
        let outcome: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 0.6)], completion: done)
        }
        guard case let .failure(error)? = outcome else {
            return nil
        }
        return error
    }

    /// The record screen's outcome of record `sequence`
    func outcome(of sequence: Int) -> String? {
        pumpManager.recordStore.records.first { $0.id == sequence }?.outcome
    }

    // MARK: Found

    /// The link lost 30 min ago, and back: the patch has written record 21 since - a bolus another controller gave 10 min
    /// ago. Found as it is read: every dosing command refused, nothing written - the statuses and records read as ever,
    /// the link kept
    func testABolusAnotherControllerGaveAfterTheTakeStopsTheCommandsAndStatusesAreStillRead() throws {
        makeManager(heldState())
        firstStatusOfLink(newestRecordNotification(21))
        XCTAssertNil(pumpManager.otherControllerDetectedAt, "the status shows nothing running")
        XCTAssertEqual(pumpManager.state.unlinkedSpans.count, 1)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 21, patchId: Self.patchId, start: onPatch(10 * Self.minute), amount: 1, delivered: 1)
        )
        syncRecords()

        let detectedAt = try XCTUnwrap(pumpManager.otherControllerDetectedAt)
        XCTAssertEqual(delegate.savedState?["otherControllerDetectedAt"] as? Date, detectedAt, "saved")
        XCTAssertEqual(outcome(of: 21), "unmatched")

        let written = link.writes.count
        XCTAssertTrue(isOtherControllerDetected(commandBolus(1)))
        XCTAssertTrue(isOtherControllerDetected(commandTempBasal(1, duration: 30 * Self.minute)))
        XCTAssertTrue(isOtherControllerDetected(commandTempBasal(0, duration: 0)))
        XCTAssertTrue(isOtherControllerDetected(commandSuspend()))
        XCTAssertTrue(isOtherControllerDetected(commandResume()))
        XCTAssertTrue(isOtherControllerDetected(commandScheduleWrite()))
        XCTAssertEqual(link.writes.count, written, "nothing sent")
        XCTAssertNil(pumpManager.state.pendingBolus)
        XCTAssertNil(pumpManager.state.pendingTempBasal)

        // Statuses and records as ever
        link.deliverFullStatus(notification: newestRecordNotification(22), duringReconnect: false)
        settle()
        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 22)
        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 22, patchId: Self.patchId))
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 22)
        XCTAssertEqual(link.disconnects, [])
        XCTAssertEqual(link.releaseDisconnects, 0)
        XCTAssertFalse(pumpManager.isControlReleased)
        XCTAssertEqual(pumpManager.otherControllerDetectedAt, detectedAt, "found once")
    }

    /// The first status of the link shows a temp basal another controller set 10 min ago: found there, before any command
    func testATempBasalAnotherControllerRunsAtTheFirstStatusOfTheLinkIsFoundBeforeAnyCommand() {
        makeManager(heldState())
        firstStatusOfLink(tempBasalNotification(since: onPatch(10 * Self.minute), rate: 2))

        XCTAssertNotNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNotNil(delegate.savedState?["otherControllerDetectedAt"] as? Date)
        XCTAssertTrue(isOtherControllerDetected(commandTempBasal(0.8, duration: 30 * Self.minute)))
        XCTAssertEqual(link.writes.count, 0)
    }

    /// Found, then the app killed: the next run refuses as well
    func testARelaunchKeepsWhatWasFound() throws {
        makeManager(heldState())
        firstStatusOfLink(tempBasalNotification(since: onPatch(10 * Self.minute), rate: 2))
        let detectedAt = try XCTUnwrap(pumpManager.otherControllerDetectedAt)

        try restart(from: delegate.savedState)
        XCTAssertEqual(pumpManager.otherControllerDetectedAt, detectedAt)
        XCTAssertEqual(pumpManager.state.unlinkedSpans.count, 1)
        XCTAssertNotNil(pumpManager.state.lastContactAt)
        XCTAssertTrue(isOtherControllerDetected(commandBolus(0.5)))
        XCTAssertEqual(link.writes.count, 0)
    }

    // MARK: Not found

    /// What started before the last contact, 5 min ago, or within the slack after it, is not another controller's: a
    /// temp basal running since 10 min ago, a bolus 8 min ago, one 4.5 min ago
    func testWhatStartedBeforeTheLastContactOrWithinTheSlackIsNotAnotherControllers() {
        makeManager(heldState(lastContactAgo: 5 * Self.minute))
        firstStatusOfLink(tempBasalNotification(since: onPatch(10 * Self.minute), rate: 2, sequence: 22))
        XCTAssertNil(pumpManager.otherControllerDetectedAt)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 21, patchId: Self.patchId, start: onPatch(8 * Self.minute), amount: 1, delivered: 1)
        )
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 22, patchId: Self.patchId, start: onPatch(4.5 * Self.minute), amount: 1, delivered: 1)
        )
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 22)
        XCTAssertEqual(outcome(of: 22), "unmatched")
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
    }

    /// The temp basal of ours running across a patch-local half hour, 8:43 min ago, while the link was lost: the patch
    /// restarted it there, and the first status of the link shows it so. Its first part's record is ours too.
    func testThePatchsRestartOfOurTempBasalOnTheHalfHourIsNotAnotherControllers() {
        let state = heldState()
        let tempBasal = runningTempBasal(rate: 1.2, startedAgo: 20 * Self.minute, duration: 60 * Self.minute, pumpStartTime: onPatch(20 * Self.minute))
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        makeManager(state)
        let halfHour = Self.patchTime(400_000_123 - 523)

        firstStatusOfLink(tempBasalNotification(since: halfHour, rate: 1.2, sequence: 21))
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertTrue(pumpManager.state.basalDose === tempBasal)
        XCTAssertFalse(tempBasal.isFinished)

        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 21,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: onPatch(20 * Self.minute),
            end: halfHour,
            rate: 1.2,
            delivered: 0.2
        ))
        syncRecords()
        XCTAssertEqual(outcome(of: 21), "part of running temp basal \(tempBasal.startDate)")
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
    }

    /// A temp basal record starting on a patch-local half hour that matches nothing - a part of a temp basal of ours that
    /// ended long since, the patch restarted it there: not another controller's. One starting off the half hour is.
    func testAnUnmatchedTempBasalRecordOnTheHalfHourIsNotAnotherControllers() {
        makeManager(heldState())
        firstStatusOfLink(newestRecordNotification(21))
        let halfHour = Self.patchTime(400_000_123 - 523)

        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 21,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: halfHour,
            end: halfHour.addingTimeInterval(4 * Self.minute),
            rate: 1.2,
            delivered: 0.1
        ))
        syncRecords()
        XCTAssertEqual(outcome(of: 21), "unmatched")
        XCTAssertNil(pumpManager.otherControllerDetectedAt)

        notifyNewestRecord(22)
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 22,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: halfHour.addingTimeInterval(4 * Self.minute),
            end: halfHour.addingTimeInterval(6 * Self.minute),
            rate: 2,
            delivered: 0.05
        ))
        syncRecords()
        XCTAssertEqual(outcome(of: 22), "unmatched")
        XCTAssertNotNil(pumpManager.otherControllerDetectedAt)
    }

    /// Taken back at record 22, the other controller's bolus and temp basal records of the loan written as the take
    /// waited for the link - read after a later span of no link they started in: the loan's, not looked at
    func testRecordsOfTheLoanAreNotAnotherControllersEvenInsideASpanWithoutTheLink() {
        takeBack(loanState(releasedAgo: 60 * Self.minute))
        firstStatusOfLink(newestRecordNotification(22))
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 22)
        XCTAssertNotNil(pumpManager.state.lastContactAt, "the take's status is the last contact")
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty, "the take's own status ends no span")

        // The link lost 20 min ago, and back
        pumpManager.state.lastContactAt = Date.now.addingTimeInterval(-20 * Self.minute)
        firstStatusOfLink(newestRecordNotification(22))
        XCTAssertEqual(pumpManager.state.unlinkedSpans.count, 1)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 21, patchId: Self.patchId, start: onPatch(15 * Self.minute), amount: 0.4, delivered: 0.4)
        )
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 22,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: onPatch(14 * Self.minute),
            end: onPatch(12 * Self.minute),
            rate: 2,
            delivered: 0.05
        ))
        syncRecords()
        XCTAssertEqual(outcome(of: 21), MedtrumPumpManager.loanWindowOutcome)
        XCTAssertEqual(outcome(of: 22), MedtrumPumpManager.loanWindowOutcome)
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
    }

    /// Released, a last contact kept: statuses are dropped and no record read - nothing looked for. Taken back, the take's
    /// own status shows the other controller's temp basal: the loan's.
    func testNothingIsLookedForWhileReleasedNorAtTheTakesOwnStatus() {
        let state = loanState(releasedAgo: 40 * Self.minute)
        state.lastContactAt = Date.now.addingTimeInterval(-Self.hour)
        makeManager(state)
        let theirs = tempBasalAndNewestRecordNotification(since: onPatch(10 * Self.minute), rate: 2, newestRecord: 21)

        firstStatusOfLink(theirs)
        syncRecords()
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertEqual(recordReads, 0)

        pumpManager.takeControl()
        settle()
        firstStatusOfLink(theirs)
        XCTAssertFalse(pumpManager.state.takeUpPending)
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 21)
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
    }

    /// A patch never handed off is not looked at, nor is its last contact kept
    func testAPatchNeverHandedOffIsNotLookedAt() {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        state.patchUTCOffset = 0
        alignPatchClock(state, patchTime: Self.loanPatchNow)
        makeManager(state)

        firstStatusOfLink(tempBasalNotification(since: onPatch(10 * Self.minute), rate: 2))

        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNil(pumpManager.state.lastContactAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertNil(delegate.savedState?["lastContactAt"])
    }

    // MARK: Lifted

    /// Found: a take lifts it - what the other controller did so far is no longer looked for - and the next temp basal
    /// goes out
    func testATakeLiftsTheRefusal() {
        let state = tempBasalPatch()
        state.releasedAt = Date.now.addingTimeInterval(-2 * Self.hour)
        state.releasedAtSequence = 0
        state.controlTakenAt = Date.now.addingTimeInterval(-Self.hour)
        state.controlTakenAtSequence = 1
        state.lastContactAt = Date.now.addingTimeInterval(-30 * Self.minute)
        state.unlinkedSpans = [DateInterval(start: state.lastContactAt ?? .distantPast, end: Date.now.addingTimeInterval(-5 * Self.minute))]
        state.otherControllerDetectedAt = Date.now.addingTimeInterval(-5 * Self.minute)
        makeManager(state)
        XCTAssertTrue(isOtherControllerDetected(commandTempBasal(2.1, duration: 30 * Self.minute)))

        let before = Date.now
        pumpManager.takeControl()
        settle()
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNotNil(delegate.savedState, "the host told")
        XCTAssertNil(delegate.savedState?["otherControllerDetectedAt"])
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertGreaterThanOrEqual(pumpManager.state.lastContactAt ?? .distantPast, before)
        XCTAssertFalse(pumpManager.isControlReleased)

        link.script(CommandType.SET_TEMP_BASAL, fragments: Self.tempBasalAnswer)
        XCTAssertNil(commandTempBasal(2.1, duration: 30 * Self.minute))
        settle()
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_TEMP_BASAL])
    }

    /// Found: a release clears it, and with it what was kept to look for another controller
    func testAReleaseClearsWhatWasFound() {
        let state = heldState()
        state.unlinkedSpans = [DateInterval(start: state.lastContactAt ?? .distantPast, end: Date.now.addingTimeInterval(-5 * Self.minute))]
        state.otherControllerDetectedAt = Date.now.addingTimeInterval(-5 * Self.minute)
        makeManager(state)
        XCTAssertNil(releaseRefusal())

        pumpManager.releaseControl()

        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
        XCTAssertNil(pumpManager.state.lastContactAt)
        XCTAssertTrue(pumpManager.state.unlinkedSpans.isEmpty)
        XCTAssertEqual(delegate.savedState?["controlReleased"] as? Bool, true)
        XCTAssertNil(delegate.savedState?["otherControllerDetectedAt"])
        XCTAssertNil(delegate.savedState?["unlinkedSpans"])
    }
}

extension MedtrumManagerTestCase {
    /// `otherControllerDetected`, as is or as the patch's state a dosing command fails with
    func isOtherControllerDetected(_ error: Error?) -> Bool {
        var error = error
        if case let .deviceState(inner)? = error as? PumpManagerError {
            error = inner.map { $0 as Error }
        }
        guard case .otherControllerDetected? = error as? MedtrumConnectError else {
            return false
        }
        return true
    }
}
