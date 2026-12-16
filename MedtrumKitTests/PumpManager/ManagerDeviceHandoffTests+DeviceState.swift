import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerDeviceHandoffTests {
    /// The other controller's report of the patch, as the host hands it over
    func syncDeviceState(_ facts: [String: Any], managerIdentifier: String = "Medtrum", asOf: Date = Date.now) {
        let report = DeviceStateReport(managerIdentifier: managerIdentifier, asOf: asOf, state: facts)
        let done = expectation(description: "syncDeviceState")
        let manager = pumpManager!
        Task {
            await manager.syncDeviceState(from: report)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        settle()
    }

    /// The temp basal of ours left running at the release, final: 20 min - to the release - 0.4 U by its rate
    func assertOurTempBasalEndedWhereControlWasReleased(file: StaticString = #filePath, line: UInt = #line) {
        let final = reports(of: .tempBasal).last
        XCTAssertEqual(final?.isMutable, false, file: file, line: line)
        XCTAssertEqual(final.map { $0.endDate.timeIntervalSince($0.startDate) } ?? 0, 20 * Self.minute, accuracy: 1, file: file, line: line)
        XCTAssertEqual(final?.deliveredUnits ?? 0, 0.4, accuracy: 0.001, file: file, line: line)
        let suspend = reports(of: .suspend)
        XCTAssertEqual(suspend.count, 1, file: file, line: line)
        XCTAssertEqual(suspend.first?.startDate.timeIntervalSinceNow ?? -100, 0, accuracy: 2, "at now", file: file, line: line)
    }

    // MARK: The session ending during the loan

    /// Forced out while released: our temp basal ends where control was released, the suspend at now - and the loan ends
    /// with its patch: the next one is set up here, nothing waiting on a take
    func testAForcedDeactivationWhileReleasedEndsOurTempBasalAtTheReleaseAndTheLoan() {
        let state = loanState()
        leaveTempBasalOfOurs(in: state)
        makeManager(state)

        pumpManager.forceDeactivatePatch()
        settle()

        assertNothingWentToThePatch()
        XCTAssertEqual(link.disconnects, [true])
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertFalse(pumpManager.hasDevice)
        assertOurTempBasalEndedWhereControlWasReleased()
        XCTAssertFalse(pumpManager.isControlReleased)
        XCTAssertTrue(pumpManager.isControlReady)
        XCTAssertNil(pumpManager.state.releasedAt)
        XCTAssertNil(pumpManager.state.controlTakenAt)
        XCTAssertNil(delegate.savedState?["controlReleased"])
        XCTAssertEqual(delegate.controlReadies, 0)
    }

    /// The same taken back, no status since: the loan's window not closed - ended where control was released
    func testAForcedDeactivationBeforeTheFirstStatusAfterTheTakeEndsOurTempBasalAtTheRelease() {
        let state = loanState()
        leaveTempBasalOfOurs(in: state)
        takeBack(state)

        pumpManager.forceDeactivatePatch()
        settle()

        assertOurTempBasalEndedWhereControlWasReleased()
        XCTAssertFalse(pumpManager.state.takeUpPending)
        XCTAssertNil(pumpManager.state.releasedAt)
    }

    /// Never released: a forced deactivation ends the temp basal at now, as ever
    func testAForcedDeactivationNeverReleasedEndsOurTempBasalAtNow() {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        state.basalDose = runningTempBasal(rate: 1.2, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalState = .tempBasal
        makeManager(state)

        pumpManager.forceDeactivatePatch()
        settle()

        let final = reports(of: .tempBasal).last
        XCTAssertEqual(final?.isMutable, false)
        XCTAssertEqual(final.map { $0.endDate.timeIntervalSince($0.startDate) } ?? 0, 10 * Self.minute, accuracy: 2)
        XCTAssertFalse(pumpManager.isControlReleased)
    }

    // MARK: The other controller's reports

    /// No patch in it - deactivated on the other controller: the session ends here, our temp basal at the release, the
    /// suspend at now - nothing sent, the link left alone, control still released
    func testAReportOfNoPatchEndsTheSessionAndOurTempBasalAtTheRelease() {
        let state = loanState()
        leaveTempBasalOfOurs(in: state)
        makeManager(state)
        XCTAssertTrue(pumpManager.hasDevice)

        syncDeviceState(["patchId": Data(), "patchSessionEnded": true, "pumpState": PatchState.none.rawValue])

        assertNothingWentToThePatch()
        XCTAssertEqual(link.disconnects, [])
        XCTAssertFalse(pumpManager.hasDevice)
        XCTAssertTrue(pumpManager.state.patchSessionEnded)
        XCTAssertTrue(pumpManager.isControlReleased)
        assertOurTempBasalEndedWhereControlWasReleased()

        // Told again: nothing more
        let batches = delegate.batches.count
        syncDeviceState(["patchId": Data()])
        XCTAssertEqual(delegate.batches.count, batches)
    }

    /// Another patch in it: as for none
    func testAReportOfAnotherPatchEndsTheSession() {
        let state = loanState()
        leaveTempBasalOfOurs(in: state)
        makeManager(state)

        syncDeviceState(["patchId": UInt64(0x4D3).toData(length: 4), "patchSessionEnded": false, "pumpState": PatchState.active.rawValue])

        XCTAssertFalse(pumpManager.hasDevice)
        XCTAssertTrue(pumpManager.isControlReleased)
        assertOurTempBasalEndedWhereControlWasReleased()
    }

    /// The same patch: its facts only - a reservoir newer than ours, the battery, its state, with no alert - nothing booked,
    /// our temp basal left as it is
    func testAReportOfTheSamePatchUpdatesItsFactsOnly() {
        let state = loanState()
        let tempBasal = leaveTempBasalOfOurs(in: state)
        state.reservoirReadAt = Date.now.addingTimeInterval(-30 * Self.minute)
        makeManager(state)
        let patchId = pumpManager.state.patchId
        let batches = delegate.batches.count
        let alerts = delegate.alerts.count

        syncDeviceState([
            "patchId": patchId,
            "patchSessionEnded": false,
            "pumpState": PatchState.hourlyMaxSuspended.rawValue,
            "reservoir": 120.5,
            "reservoirReadAt": Date.now.addingTimeInterval(-5 * Self.minute),
            "battery": 1.4
        ])

        XCTAssertEqual(pumpManager.state.reservoir, 120.5)
        XCTAssertEqual(pumpManager.state.battery, 1.4)
        XCTAssertEqual(pumpManager.state.pumpState, .hourlyMaxSuspended)
        XCTAssertEqual(delegate.alerts.count, alerts, "the other controller raised it")
        XCTAssertEqual(delegate.batches.count, batches, "nothing booked")
        XCTAssertTrue(pumpManager.state.basalDose === tempBasal)
        XCTAssertFalse(tempBasal.isFinished)
        XCTAssertTrue(pumpManager.hasDevice)
        assertNothingWentToThePatch()

        // An older reservoir is not taken
        syncDeviceState(["patchId": patchId, "reservoir": 130.0, "reservoirReadAt": Date.now.addingTimeInterval(-60 * Self.minute)])
        XCTAssertEqual(pumpManager.state.reservoir, 120.5)
    }

    /// Not released, or not ours: ignored
    func testAReportIsTakenOnlyWhileReleasedAndOnlyOurs() {
        makeManager(activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150))
        syncDeviceState(["patchId": Data()])
        XCTAssertTrue(pumpManager.hasDevice)

        releasedManager()
        syncDeviceState(["patchId": Data()], managerIdentifier: "Omnipod")
        XCTAssertTrue(pumpManager.hasDevice)
    }

    /// The report carries the facts only, and one handed back to a released manager of the same patch changes nothing
    func testTheExportedReportCarriesTheFactsOnly() {
        makeManager(activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150))
        let report = pumpManager.exportStateReport()

        XCTAssertEqual(report.managerIdentifier, "Medtrum")
        XCTAssertTrue(Set(report.state.keys).isSubset(of: MedtrumPumpManager.reportedStateKeys))
        XCTAssertEqual(report.state["patchId"] as? Data, pumpManager.state.patchId)
        XCTAssertNil(report.state["sessionToken"])
        XCTAssertNil(report.state["basalDose"])

        releasedManager()
        let batches = delegate.batches.count
        syncDeviceState(report.state, asOf: report.asOf)
        XCTAssertTrue(pumpManager.hasDevice)
        XCTAssertEqual(pumpManager.state.reservoir, 150)
        XCTAssertEqual(delegate.batches.count, batches)
    }

    /// Kept across a relaunch, cleared by a take
    func testOtherControllerDetectedAtIsClearedByATake() throws {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        let detectedAt = Date.now.addingTimeInterval(-Self.minute)
        state.otherControllerDetectedAt = detectedAt
        makeManager(state)
        XCTAssertEqual(pumpManager.otherControllerDetectedAt, detectedAt)

        try restart(from: delegate.savedState ?? pumpManager.state.rawValue)
        XCTAssertEqual(pumpManager.otherControllerDetectedAt, detectedAt)

        pumpManager.takeControl()
        settle()
        XCTAssertNil(pumpManager.otherControllerDetectedAt)
    }
}
