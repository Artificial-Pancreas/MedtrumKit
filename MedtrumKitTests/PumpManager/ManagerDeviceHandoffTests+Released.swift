import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerDeviceHandoffTests {
    /// Patch `patchId` at record 20, running its schedule, released
    @discardableResult func releasedManager() -> MedtrumPumpManager {
        makeManager(activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150))
        XCTAssertNil(releaseRefusal())
        pumpManager.releaseControl()
        XCTAssertTrue(pumpManager.isControlReleased)
        settle()
        return pumpManager
    }

    func assertNothingWentToThePatch(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(link.connects, 0, "connected", file: file, line: line)
        XCTAssertEqual(link.requestedCommands, [], "written", file: file, line: line)
    }

    // MARK: Released

    func testEveryCommandWhileReleasedFailsAsReleasedAndWritesNothing() {
        releasedManager()
        let batchesBefore = delegate.batches.count

        XCTAssertTrue(isControlReleased(commandBolus(1)), "bolus")
        XCTAssertTrue(isControlReleased(commandTempBasal(1.2, duration: 30 * Self.minute)), "temp basal")
        XCTAssertTrue(isControlReleased(commandTempBasal(0, duration: 0)), "cancel temp basal")
        XCTAssertTrue(isControlReleased(commandSuspend()), "suspend")
        XCTAssertTrue(isControlReleased(commandResume()), "resume")
        guard case let .failure(cancelError)? = commandCancelBolus() else {
            XCTFail("cancel bolus did not fail")
            return
        }
        XCTAssertTrue(isControlReleased(cancelError), "cancel bolus")

        let schedule: Result<BasalRateSchedule, Error>? = completion(of: "syncBasalRateSchedule") { done in
            self.pumpManager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 0.8)], completion: done)
        }
        guard case let .failure(scheduleError)? = schedule else {
            XCTFail("basal schedule push did not fail")
            return
        }
        XCTAssertTrue(isControlReleased(scheduleError), "basal schedule")

        let cleared: Bool? = completion(of: "clearAlert") { done in
            self.pumpManager.clearAlert(alertType: .hourly, completion: done)
        }
        XCTAssertEqual(cleared, false)
        let updated: MedtrumUpdatePatchResult? = completion(of: "updatePatchSettings") { done in
            self.pumpManager.updatePatchSettings(completion: done)
        }
        guard case .failure? = updated else {
            XCTFail("patch settings update did not fail")
            return
        }
        let deactivated: MedtrumDeactivatePatchResult? = completion(of: "deactivatePatch") { done in
            self.pumpManager.deactivatePatch(done)
        }
        guard case .failure? = deactivated else {
            XCTFail("deactivation did not fail")
            return
        }
        let primed: MedtrumPrimePatchResult? = completion(of: "primePatch") { done in
            self.pumpManager.primePatch(done)
        }
        guard case .failure? = primed else {
            XCTFail("priming did not fail")
            return
        }
        let activated: MedtrumActivatePatchResult? = completion(of: "activatePatch") { done in
            self.pumpManager.activatePatch(done)
        }
        guard case .failure? = activated else {
            XCTFail("activation did not fail")
            return
        }

        let synced: Date?? = completion(of: "syncPumpData") { done in
            self.pumpManager.syncPumpData(completion: done)
        }
        XCTAssertEqual(synced, .some(nil))
        let current: Date?? = completion(of: "ensureCurrentPumpData") { done in
            self.pumpManager.ensureCurrentPumpData(completion: done)
        }
        XCTAssertEqual(current, .some(nil))
        let refreshed: Bool? = completion(of: "refreshDeliveredUnits") { done in
            Task { done(await self.pumpManager.refreshDeliveredUnits()) }
        }
        XCTAssertEqual(refreshed, false)
        let filled: RecordHistoryFill? = completion(of: "fillRecordHistory") { done in
            Task { done(await self.pumpManager.fillRecordHistory()) }
        }
        XCTAssertNotNil(filled)
        StateSyncer.syncTime(pumpManager: pumpManager)
        syncRecords()
        XCTAssertNil(pumpManager.heartbeatSync())

        settle()
        assertNothingWentToThePatch()
        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertEqual(delegate.batches.count, batchesBefore, "nothing booked")
        XCTAssertNil(pumpManager.state.pendingBolus)
        XCTAssertNil(pumpManager.state.pendingTempBasal)
        XCTAssertEqual(pumpManager.state.basalDose.type, .basal)
    }

    /// A status from a link still up as the release dropped it - or one that landed after - is not taken
    func testAStatusWhileReleasedIsDropped() {
        releasedManager()
        let updatesBefore = delegate.stateUpdates

        notifyNewestRecord(25)

        XCTAssertEqual(pumpManager.state.currentSequenceNumber, 20)
        XCTAssertEqual(pumpManager.state.releasedAtSequence, 20)
        XCTAssertEqual(delegate.stateUpdates, updatesBefore)
        XCTAssertEqual(delegate.heartbeats, 0)
        assertNothingWentToThePatch()
    }

    func testARelaunchStaysReleased() throws {
        releasedManager()
        let releasedAt = pumpManager.state.releasedAt

        try restart(from: delegate.savedState)

        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertEqual(pumpManager.state.releasedAt, releasedAt)
        XCTAssertEqual(pumpManager.state.releasedAtSequence, 20)
        XCTAssertTrue(isControlReleased(commandTempBasal(1.2, duration: 30 * Self.minute)))
        assertNothingWentToThePatch()
    }

    /// The take reconnects as ever and says it is ready once; the window's end is the first status after it - the
    /// session start stays where it was
    func testTheTakeReconnectsSaysItIsReadyAndMarksTheWindowAtTheFirstStatus() {
        releasedManager()
        let sessionStart = pumpManager.state.sessionStartSequence
        let releasedAt = pumpManager.state.releasedAt
        let before = Date.now

        pumpManager.takeControl()
        settle()

        XCTAssertFalse(pumpManager.isControlReleased)
        XCTAssertTrue(pumpManager.isControlReady)
        XCTAssertEqual(link.connects, 1)
        XCTAssertEqual(delegate.controlReadies, 1)
        XCTAssertTrue(pumpManager.state.takeUpPending)
        XCTAssertGreaterThanOrEqual(pumpManager.state.controlTakenAt ?? .distantPast, before)
        XCTAssertNil(pumpManager.state.controlTakenAtSequence)
        XCTAssertEqual(pumpManager.state.releasedAt, releasedAt, "kept: where the window began")
        XCTAssertEqual(delegate.savedState?["controlReleased"] as? Bool, nil, "saved taken")

        // The patch wrote records of the other controller's meanwhile
        notifyNewestRecord(25)
        XCTAssertFalse(pumpManager.state.takeUpPending)
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 25)
        XCTAssertEqual(pumpManager.state.releasedAtSequence, 20)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, sessionStart)
        XCTAssertEqual(delegate.controlReadies, 1, "once")

        // Taken, not released: once more connects without telling of the window again
        pumpManager.takeControl()
        settle()
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 25)
        XCTAssertFalse(pumpManager.state.takeUpPending)
        XCTAssertEqual(delegate.controlReadies, 2)
    }

    /// The take with the patch out of reach: no readiness until the patch answers - its first status
    func testTheTakeOutOfReachIsReadyAtTheFirstStatus() {
        releasedManager()
        link.connectError = .failedToConnectToDevice

        pumpManager.takeControl()
        settle()
        XCTAssertFalse(pumpManager.isControlReleased)
        XCTAssertEqual(delegate.controlReadies, 0)

        link.connectError = nil
        notifyNewestRecord(20)
        XCTAssertEqual(delegate.controlReadies, 1)
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 20)
    }

    /// Taken back, the temp basal of ours left open at the release goes on as ever: a new one replaces it
    func testATempBasalWorksAgainAfterTheTake() {
        makeManager(tempBasalPatch())
        XCTAssertNil(releaseRefusal())
        pumpManager.releaseControl()
        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertTrue(isControlReleased(commandTempBasal(2.1, duration: 30 * Self.minute)))

        pumpManager.takeControl()
        settle()
        link.script(CommandType.SET_TEMP_BASAL, fragments: Self.tempBasalAnswer)
        XCTAssertNil(commandTempBasal(2.1, duration: 30 * Self.minute))
        settle()

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_TEMP_BASAL])
        XCTAssertEqual(pumpManager.state.basalDose.type, .tempBasal)
        XCTAssertEqual(reports(of: .tempBasal).count, 1)
    }

    // MARK: The patch's session while released

    /// Pinned, not decided: a forced deactivation while released ends the session here as ever - nothing sent, the
    /// temp basal of ours left open at the release finalized from our estimate, a suspend reported - and stays released
    func testAForcedDeactivationWhileReleasedEndsTheSessionHereAndStaysReleased() {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        state.basalDose = runningTempBasal(rate: 1.2, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)
        XCTAssertNil(releaseRefusal())
        pumpManager.releaseControl()
        XCTAssertTrue(pumpManager.isControlReleased)

        pumpManager.forceDeactivatePatch()
        settle()

        assertNothingWentToThePatch()
        XCTAssertEqual(link.disconnects, [true])
        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertNil(pumpManager.state.releasedAtSequence, "another patch's records from here on")
        XCTAssertNotNil(pumpManager.state.releasedAt)
        let tempBasal = reports(of: .tempBasal).last
        XCTAssertEqual(tempBasal?.isMutable, false, "finalized from our estimate")
        XCTAssertEqual(reports(of: .suspend).count, 1)

        // Taken back: no patch to take - not ready - and a new one can be set up from here
        pumpManager.takeControl()
        settle()
        XCTAssertFalse(pumpManager.isControlReleased)
        XCTAssertEqual(delegate.controlReadies, 0)
        XCTAssertEqual(link.connects, 0)
    }
}
