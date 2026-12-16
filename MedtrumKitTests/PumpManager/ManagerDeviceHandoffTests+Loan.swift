import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerDeviceHandoffTests {
    /// The patch clock now: no patch-local midnight (UTC) within the 90 min before it
    static let loanPatchNow = patchTime(400_000_123)

    /// `ago` before now, on the patch clock
    func onPatch(_ ago: TimeInterval) -> Date {
        Self.loanPatchNow.addingTimeInterval(-ago)
    }

    /// Patch `patchId` on its schedule of 0.5 U/h, every record up to `sequence` read, released `releasedAgo` ago at
    /// record `sequence` - as saved, read back by a relaunch
    func loanState(releasedAgo: TimeInterval = .minutes(40), sequence: Int = 20) -> MedtrumPumpState {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: sequence, reservoir: 150)
        state.sessionStartSequence = 0
        state.patchUTCOffset = 0
        alignPatchClock(state, patchTime: Self.loanPatchNow)
        state.isControlReleased = true
        state.releasedAt = Date.now.addingTimeInterval(-releasedAgo)
        state.releasedAtSequence = sequence
        return state
    }

    /// 1.2 U/h of ours, started `startedAgo` ago for `duration`, running at the release
    @discardableResult func leaveTempBasalOfOurs(
        in state: MedtrumPumpState,
        startedAgo: TimeInterval = .minutes(60),
        duration: TimeInterval = .minutes(90)
    ) -> UnfinalizedDose {
        let tempBasal = runningTempBasal(rate: 1.2, startedAgo: startedAgo, duration: duration, pumpStartTime: onPatch(startedAgo))
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        return tempBasal
    }

    func takeBack(_ state: MedtrumPumpState) {
        makeManager(state)
        pumpManager.takeControl()
        settle()
        XCTAssertFalse(pumpManager.isControlReleased)
        XCTAssertTrue(pumpManager.state.takeUpPending)
    }

    /// A notification of the scheduled basal since `since` ago, naming `sequence` the newest record
    func notifySchedule(since ago: TimeInterval, sequence: Int) {
        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: sequence, patchId: Self.patchId, start: onPatch(ago), rate: 0.5))
        settle()
    }

    var recordReads: Int {
        link.writtenCommands.filter { $0 == CommandType.GET_RECORD }.count
    }

    var bolusNotCountedAlerts: Int {
        delegate.alerts.filter { $0.identifier.alertIdentifier.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted") }.count
    }

    // MARK: The temp basal of ours left running at the release

    /// Released 40 min ago with 1.2 U/h of ours running since 60 min ago; the other controller bolused (21), cancelled
    /// ours 30 min ago (22, its record), ran 2 U/h of its own (23) and went back to the schedule 20 min ago. Relaunched
    /// mid-loan, taken back, and relaunched again before the patch was heard from: nothing is read until a status names
    /// the newest record. Ours goes final from its record - 30 min, 0.6 U - the other controller's nothing of ours: no
    /// dose, no warning, its schedule in place unreported.
    func testOurTempBasalTheOtherControllerCancelledGoesFinalFromItsRecordAtTheCancel() throws {
        let state = loanState()
        let tempBasal = leaveTempBasalOfOurs(in: state)
        takeBack(state)
        XCTAssertEqual(releaseRefusal(), "the patch was not heard from since control was taken")

        try restart(from: delegate.savedState)
        XCTAssertTrue(pumpManager.state.takeUpPending)
        syncRecords()
        XCTAssertEqual(recordReads, 0, "nothing read before the window's end is known")

        notifyNewestRecord(23)
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 23)
        XCTAssertFalse(pumpManager.state.takeUpPending)
        XCTAssertFalse(pumpManager.state.basalDose.isFinished, "a status naming no basal ends nothing")

        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(sequence: 21, patchId: Self.patchId, start: onPatch(50 * Self.minute), amount: 0.3, delivered: 0.3))
        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 22,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: onPatch(60 * Self.minute),
            end: onPatch(30 * Self.minute),
            rate: 1.2,
            delivered: 0.6
        ))
        notifySchedule(since: 20 * Self.minute, sequence: 23)

        XCTAssertEqual(recordReads, 2, "settled by its own record")
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 22)
        let final = try XCTUnwrap(reports(of: .tempBasal).last)
        XCTAssertEqual(final.isMutable, false)
        XCTAssertEqual(final.startDate.timeIntervalSince(tempBasal.startDate), 0, accuracy: 0.001)
        XCTAssertEqual(final.endDate.timeIntervalSince(final.startDate), 30 * Self.minute, accuracy: 1)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.6, accuracy: 0.001)
        XCTAssertTrue(reports(of: .bolus).isEmpty)
        XCTAssertTrue(reports(of: .basal).isEmpty, "the other controller's schedule is not reported")
        XCTAssertEqual(pumpManager.state.basalDose.type, .basal)
        XCTAssertTrue(pumpManager.state.basalDoseIsPlaceholder)
        XCTAssertEqual(pumpManager.state.basalDose.startDate.timeIntervalSinceNow, -20 * Self.minute, accuracy: 2)
        XCTAssertEqual(pumpManager.state.basalState, .active)

        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 23,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: onPatch(30 * Self.minute - 5),
            end: onPatch(20 * Self.minute),
            rate: 2,
            delivered: 0.3
        ))
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 23)
        XCTAssertEqual(bolusNotCountedAlerts, 0)
        XCTAssertTrue(pumpManager.state.uncertainDeliveries.isEmpty)
        XCTAssertEqual(reports(of: .tempBasal).count, 1, "the other controller's temp basal is not ours")
        XCTAssertNil(releaseRefusal(), "the loan's records read")
    }

    /// 1.2 U/h of ours for 30 min, started 50 min ago, ran its course 20 min ago, 10 min into the loan: final from its
    /// record, 30 min, 0.6 U
    func testOurTempBasalThatRanItsCourseDuringTheLoanGoesFinalFromItsRecord() throws {
        let state = loanState()
        leaveTempBasalOfOurs(in: state, startedAgo: 50 * Self.minute, duration: 30 * Self.minute)
        takeBack(state)
        notifyNewestRecord(21)

        link.script(CommandType.GET_RECORD, PatchBytes.basalRecord(
            sequence: 21,
            patchId: Self.patchId,
            type: .ABSOLUTE_TEMP,
            start: onPatch(50 * Self.minute),
            end: onPatch(20 * Self.minute),
            rate: 1.2,
            delivered: 0.6
        ))
        notifySchedule(since: 20 * Self.minute, sequence: 21)

        let final = try XCTUnwrap(reports(of: .tempBasal).last)
        XCTAssertEqual(final.isMutable, false)
        XCTAssertEqual(final.endDate.timeIntervalSince(final.startDate), 30 * Self.minute, accuracy: 1)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.6, accuracy: 0.001)
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 21)
    }

    /// Its record is not among those the patch still has to give - an alarm's, then one that can't be read: it ends
    /// where control was released, 20 min after it started - 0.4 U by its rate
    func testOurTempBasalWhoseRecordIsNotFoundEndsWhereControlWasReleased() throws {
        let state = loanState()
        leaveTempBasalOfOurs(in: state)
        takeBack(state)
        notifyNewestRecord(22)

        link.script(CommandType.GET_RECORD, PatchBytes.otherRecord(type: 3, sequence: 21, patchId: Self.patchId))
        link.script(CommandType.GET_RECORD, .garbled(PatchBytes.otherRecord(type: 3, sequence: 22, patchId: Self.patchId)))
        notifySchedule(since: 20 * Self.minute, sequence: 22)

        let final = try XCTUnwrap(reports(of: .tempBasal).last)
        XCTAssertEqual(final.isMutable, false)
        XCTAssertEqual(final.endDate.timeIntervalSince(final.startDate), 20 * Self.minute, accuracy: 1)
        XCTAssertEqual(final.deliveredUnits ?? 0, 0.4, accuracy: 0.001)
        XCTAssertTrue(pumpManager.state.basalDoseIsPlaceholder)
    }

    /// The other controller left ours running: a status shows it - nothing ends, nothing is reported
    func testOurTempBasalStillRunningAtTheTakeRunsOn() {
        let state = loanState()
        let tempBasal = leaveTempBasalOfOurs(in: state)
        takeBack(state)
        notifyNewestRecord(20)

        link.notify(PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: 20, patchId: Self.patchId, start: onPatch(60 * Self.minute), rate: 1.2))
        settle()

        XCTAssertTrue(pumpManager.state.basalDose === tempBasal)
        XCTAssertFalse(tempBasal.isFinished)
        XCTAssertFalse(pumpManager.state.basalDoseIsPlaceholder)
        XCTAssertEqual(recordReads, 0)
        XCTAssertTrue(reports(of: .tempBasal).allSatisfy(\.isMutable))
    }

    // MARK: The loan's records

    /// Released at record 20, taken back at 23: boluses 21-23 are the other controller's - neither matched nor told of.
    /// 20, written before the release, and 24, after the take, are told of as ever.
    func testBolusRecordsInsideTheLoanAreNotToldOfAndThoseJustOutsideAre() {
        let state = loanState()
        state.syncedSequenceNumber = 19
        takeBack(state)
        notifyNewestRecord(23)
        notifyNewestRecord(24)
        XCTAssertEqual(releaseRefusal(), "the records of the last loan are not read yet")

        for (sequence, ago, units) in [(20, 45.0, 0.5), (21, 30.0, 0.3), (22, 20.0, 0.4), (23, 10.0, 0.2), (24, 1.0, 0.6)] {
            link.script(
                CommandType.GET_RECORD,
                PatchBytes.bolusRecord(sequence: sequence, patchId: Self.patchId, start: onPatch(ago * Self.minute), amount: units, delivered: units)
            )
        }
        syncRecords()

        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 24)
        XCTAssertEqual(bolusNotCountedAlerts, 2, "records 20 and 24")
        XCTAssertTrue(reports(of: .bolus).isEmpty)
        let outcome = { (sequence: Int) in self.pumpManager.recordStore.records.first { $0.id == sequence }?.outcome }
        XCTAssertEqual(outcome(20), "unmatched")
        XCTAssertEqual(outcome(21), MedtrumPumpManager.loanWindowOutcome)
        XCTAssertEqual(outcome(23), MedtrumPumpManager.loanWindowOutcome)
        XCTAssertEqual(outcome(24), "unmatched")
        XCTAssertNil(releaseRefusal())
    }

    // MARK: What the other controller left running

    /// A temp basal of the other controller's runs at the take: in place as the schedule, unreported, never warned of -
    /// one started after the take is, as ever
    func testATempBasalOfTheOtherControllersRunningAtTheTakeIsNotWarnedOf() {
        takeBack(loanState())
        notifyNewestRecord(21)

        let theirs = PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: 21, patchId: Self.patchId, start: onPatch(10 * Self.minute), rate: 2)
        link.notify(theirs)
        settle()
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)
        XCTAssertTrue(pumpManager.state.basalDoseIsPlaceholder)
        link.notify(theirs)
        settle()
        XCTAssertTrue(pumpManager.state.uncertainDeliveries.isEmpty)
        XCTAssertTrue(delegate.batches.allSatisfy { $0.events.isEmpty })

        link.notify(PatchBytes.basalNotification(type: .ABSOLUTE_TEMP, sequence: 22, patchId: Self.patchId, start: Self.loanPatchNow.addingTimeInterval(5), rate: 3))
        settle()
        XCTAssertEqual(pumpManager.state.uncertainDeliveries.map(\.cause), [.unknownSegment])
    }

    /// The other controller suspended the patch 15 min ago: in place, its suspend not reported - the resume after the
    /// take is, as ever
    func testASuspendOfTheOtherControllersIsInPlaceUnreportedAndItsResumeReported() {
        takeBack(loanState())
        notifyNewestRecord(21)

        link.notify(PatchBytes.suspendNotification(suspendedAt: onPatch(15 * Self.minute)))
        settle()
        XCTAssertEqual(pumpManager.state.basalState, .suspended)
        XCTAssertEqual(pumpManager.state.basalDose.type, .suspend)
        XCTAssertTrue(reports(of: .suspend).isEmpty)
        // The host has it from the other controller's reports
        hostSuspendedSince = pumpManager.state.basalDose.startDate

        link.notify(PatchBytes.basalNotification(type: .STANDARD, sequence: 21, patchId: Self.patchId, start: Self.loanPatchNow, rate: 0.5))
        settle()
        XCTAssertEqual(reports(of: .resume).count, 1)
        XCTAssertEqual(pumpManager.state.basalDose.type, .resume)
    }
}
