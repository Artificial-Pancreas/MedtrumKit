import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerDeviceHandoffTests {
    /// Patch 237 minutes after activation, and the answer to a SetTempBasal of 2.1 U/h for 30 min over its schedule -
    /// see `ManagerTempBasalScenarioTests.testTempBasalOverTheSchedule`
    static let tempBasalPatchId: UInt64 = 237
    static let tempBasalAnswer = "12180e000000062a000200ed009835ab174000"

    func tempBasalPatch() -> MedtrumPumpState {
        activePatchState(patchId: Self.tempBasalPatchId, scheduledRate: 0.6, sequence: 1, reservoir: 184.85)
    }

    /// `controlReleased`, as is or as the patch's state a dosing command fails with
    func isControlReleased(_ error: Error?) -> Bool {
        var error = error
        if case let .deviceState(inner)? = error as? PumpManagerError {
            error = inner.map { $0 as Error }
        }
        guard case .controlReleased? = error as? MedtrumConnectError else {
            return false
        }
        return true
    }

    /// Waits for `condition`, 5 s at most, looking every 2 ms
    func waitUntil(_ description: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date.now.addingTimeInterval(5)
        while !condition() {
            guard Date.now < deadline else {
                XCTFail("Not within 5 s: \(description)", file: file, line: line)
                return
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    /// Why a release would be refused now - nil if it would not
    func releaseRefusal() -> String? {
        pumpManager.commandLock.withLock {
            pumpManager.doseReportLock.withLock { pumpManager.releaseRefusal() }
        }
    }

    // MARK: Release

    /// Owner decision: a temp basal of ours open at the release is not ended from our estimate - it stays the running
    /// basal dose, to be finalized from the patch's record after the take. The state is saved before the link drops.
    func testReleaseLeavesTheTempBasalOfOursOpenAndIsSavedBeforeTheLinkDrops() {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        let tempBasal = runningTempBasal(rate: 1.2, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.basalDose = tempBasal
        state.basalState = .tempBasal
        makeManager(state)
        let savedAtTheDrop = Locked<Bool?>(nil)
        link.onReleaseDisconnect = { [delegate] in
            savedAtTheDrop.value = delegate?.savedState?["controlReleased"] as? Bool
        }
        let before = Date.now
        XCTAssertNil(releaseRefusal())

        pumpManager.releaseControl()

        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertFalse(pumpManager.isControlReady)
        XCTAssertEqual(link.releaseDisconnects, 1)
        XCTAssertEqual(savedAtTheDrop.value, true, "saved before the link dropped")
        XCTAssertGreaterThanOrEqual(pumpManager.state.releasedAt ?? .distantPast, before)
        XCTAssertEqual(pumpManager.state.releasedAtSequence, 20)
        XCTAssertNil(pumpManager.state.controlTakenAt)
        XCTAssertFalse(pumpManager.state.takeUpPending)

        XCTAssertTrue(pumpManager.state.basalDose === tempBasal, "still the running basal dose")
        XCTAssertFalse(tempBasal.isFinished)
        XCTAssertFalse(tempBasal.isFinalized)
        XCTAssertEqual(pumpManager.state.basalState, .tempBasal)
        XCTAssertTrue(pumpManager.state.awaitingRecord.isEmpty)
        settle()
        XCTAssertTrue(delegate.batches.isEmpty, "nothing reported for it")
        XCTAssertEqual(link.connects, 0)
        XCTAssertEqual(link.requestedCommands, [])

        // Released already: nothing more
        pumpManager.releaseControl()
        XCTAssertEqual(link.releaseDisconnects, 1)
    }

    func testReleaseIsRefusedWhileAnythingIsUnderWayOnThePatchOrWaitsOnIt() {
        makeManager(activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150))
        let manager: MedtrumPumpManager = pumpManager
        let dose = { self.runningTempBasal(rate: 1, startedAgo: 5 * Self.minute, duration: 30 * Self.minute) }
        let bolus = { UnfinalizedDose(doseId: UUID(), units: 1, duration: 40, activationType: .manualNoRecommendation, insulinType: nil) }
        let ending = { MedtrumPumpManager.TempBasalEnd(dose: dose(), patchEnd: nil, lastRecord: 21) }

        let states: [(String, () -> Void, () -> Void)] = [
            ("no session", { manager.state.patchSessionEnded = true }, { manager.state.patchSessionEnded = false }),
            ("a patch being set up", { manager.state.pumpState = .primed }, { manager.state.pumpState = .active }),
            ("a command in flight", { manager.activeCommands.value = [UUID(): Date.now] }, { manager.activeCommands.value = [:] }),
            ("a deactivation", { manager.isDeactivatingPatch = true }, { manager.isDeactivatingPatch = false }),
            ("a wait for the link", { manager.loopWaits.value = [UUID(): Date.now] }, { manager.loopWaits.value = [:] }),
            (
                "a bolus being sent",
                { manager.state.pendingBolus = PendingBolus(units: 1, sentAt: Date.now, sequenceAtSend: 20, automatic: false) },
                { manager.state.pendingBolus = nil }
            ),
            ("a bolus running", { manager.state.bolusDose = bolus() }, { manager.state.bolusDose = nil }),
            ("a bolus of the last run", { manager.bolusFromLastRun = bolus() }, { manager.bolusFromLastRun = nil }),
            (
                "a temp basal being sent",
                {
                    manager.state.pendingTempBasal = PendingTempBasal(
                        unitsPerHour: 1,
                        duration: 30 * Self.minute,
                        automatic: true,
                        sentAt: Date.now,
                        sequenceAtSend: 20,
                        priorSegmentStart: nil,
                        cancelledAt: nil
                    )
                },
                { manager.state.pendingTempBasal = nil }
            ),
            ("a temp basal being cancelled", { manager.tempBasalCancelInFlight = dose() }, { manager.tempBasalCancelInFlight = nil }),
            ("a temp basal unconfirmed", { manager.state.unconfirmedTempBasal = dose() }, { manager.state.unconfirmedTempBasal = nil }),
            ("a temp basal's end being read", { manager.pendingTempBasalEndStorage = ending() }, { manager.pendingTempBasalEndStorage = nil }),
            (
                "a temp basal's end to read after the bolus",
                { manager.tempBasalEndAwaitingBolus = ending() },
                { manager.tempBasalEndAwaitingBolus = nil }
            ),
            (
                "open temp basal ends to read after the bolus",
                { manager.openTempBasalEndReadAwaitsBolus = true },
                { manager.openTempBasalEndReadAwaitsBolus = false }
            ),
            (
                "a temp basal's end of the last run",
                { manager.tempBasalEndFromLastRun = (ending(), manager.state.patchId, Date.now) },
                { manager.tempBasalEndFromLastRun = nil }
            ),
            (
                "a dose waiting for its record",
                { manager.state.mutateAwaitingRecord { $0.append(dose()) } },
                { manager.state.mutateAwaitingRecord { $0.removeAll() } }
            ),
            (
                "basal doses held back",
                { manager.state.heldBasalDoses = [HeldBasalDose(dose: dose(), heldAt: Date.now)] },
                { manager.state.heldBasalDoses = [] }
            ),
            ("doses held for the unconfirmed read", { manager.heldForUnconfirmedRead = [dose()] }, { manager.heldForUnconfirmedRead = [] }),
            ("held doses on their way to the host", { manager.heldInFlight = [dose()] }, { manager.heldInFlight = [] }),
            (
                "an uncertain delivery",
                {
                    manager.state.mutateUncertainDeliveries {
                        $0.append(UncertainDelivery(kind: .bolus, cause: .unanswered, sentAt: Date.now, amount: 1, notedAt: Date.now))
                    }
                },
                { manager.state.mutateUncertainDeliveries { $0.removeAll() } }
            )
        ]

        for (what, set, reset) in states {
            set()
            manager.releaseControl()
            XCTAssertFalse(manager.isControlReleased, "released with \(what)")
            reset()
        }

        RecordSyncer.whileRunningForTesting {
            manager.releaseControl()
        }
        XCTAssertFalse(manager.isControlReleased, "released with the records being read")

        let held = DispatchSemaphore(value: 0)
        let free = DispatchSemaphore(value: 0)
        let freed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            manager.commandLock.lock()
            held.signal()
            free.wait()
            manager.commandLock.unlock()
            freed.signal()
        }
        held.wait()
        manager.releaseControl()
        XCTAssertFalse(manager.isControlReleased, "released with another operation holding the patch")
        free.signal()
        freed.wait()

        XCTAssertEqual(link.releaseDisconnects, 0)
        XCTAssertNil(manager.state.releasedAt)

        // None of it left
        XCTAssertNil(releaseRefusal())
        manager.releaseControl()
        XCTAssertTrue(manager.isControlReleased)
    }

    /// The release asked for while a temp basal's SetTempBasal is out: refused, the temp basal booked as ever - and once
    /// it is over, released with it open
    func testATempBasalInFlightHoldsTheReleaseOffAndIsBookedFirst() {
        makeManager(tempBasalPatch())
        link.script(CommandType.SET_TEMP_BASAL, fragments: Self.tempBasalAnswer)
        let writer = DispatchSemaphore(value: 0)
        link.holdWriter(until: writer)
        let done = expectation(description: "enactTempBasal")
        let outcome = Locked<PumpManagerError?>(nil)

        pumpManager.enactTempBasal(doseId: UUID(), unitsPerHour: 2.1, for: 30 * Self.minute) { error in
            outcome.value = error
            done.fulfill()
        }
        waitUntil("the SetTempBasal is out") { link.requestedCommands.contains(CommandType.SET_TEMP_BASAL) }
        pumpManager.releaseControl()
        XCTAssertFalse(pumpManager.isControlReleased, "refused while the temp basal is out")

        writer.signal()
        wait(for: [done], timeout: 5)
        XCTAssertNil(outcome.value)
        waitUntil("the command is over") { !pumpManager.isCommandActive }
        settle()
        XCTAssertEqual(reports(of: .tempBasal).count, 1, "booked")
        let tempBasal = pumpManager.state.basalDose
        XCTAssertEqual(tempBasal.type, .tempBasal)
        XCTAssertNil(releaseRefusal())

        pumpManager.releaseControl()
        XCTAssertTrue(pumpManager.isControlReleased)
        XCTAssertTrue(pumpManager.state.basalDose === tempBasal)
        XCTAssertFalse(tempBasal.isFinished)
        XCTAssertEqual(link.writtenCommands, [CommandType.SET_TEMP_BASAL])
    }

    /// The release asked for while a SetBolus is out, then while the bolus runs, then while it waits for its record:
    /// refused each time
    func testABolusHoldsTheReleaseOffWhileOutRunningAndWaitingForItsRecord() {
        let state = activePatchState(patchId: 236, scheduledRate: 0.7, sequence: 936, reservoir: 75.35)
        state.basalDose = runningTempBasal(rate: 1.25, startedAgo: 3, duration: 30 * Self.minute, pumpStartTime: Self.patchTime(397_084_662))
        state.basalState = .tempBasal
        alignPatchClock(state, patchTime: Self.patchTime(397_084_665))
        makeManager(state)
        link.script(CommandType.SET_BOLUS, fragments: "0f1343000000a903ec00f907ab17b300")
        let writer = DispatchSemaphore(value: 0)
        link.holdWriter(until: writer)
        let done = expectation(description: "enactBolus")
        let outcome = Locked<PumpManagerError?>(nil)

        pumpManager.enactBolus(doseId: UUID(), units: 0.05, activationType: .automatic) { error in
            outcome.value = error
            done.fulfill()
        }
        waitUntil("the SetBolus is out") { link.requestedCommands.contains(CommandType.SET_BOLUS) }
        pumpManager.releaseControl()
        XCTAssertFalse(pumpManager.isControlReleased, "refused while the SetBolus is out")

        writer.signal()
        wait(for: [done], timeout: 5)
        XCTAssertNil(outcome.value)
        waitUntil("the command is over") { !pumpManager.isCommandActive }
        settle()
        XCTAssertNotNil(pumpManager.state.bolusDose)
        pumpManager.releaseControl()
        XCTAssertFalse(pumpManager.isControlReleased, "refused while the bolus runs")

        // Completed: waiting for its record
        link.notify("202a0080010006a803ec00f607ab17191000e205")
        settle()
        XCTAssertNil(pumpManager.state.bolusDose)
        pumpManager.releaseControl()
        XCTAssertFalse(pumpManager.isControlReleased, "refused while the bolus waits for its record")
        XCTAssertEqual(link.releaseDisconnects, 0)
    }

    /// A temp basal past its checks as the release came in - waiting for the command lock the release held as it set its
    /// flag: it goes out no further, and nothing of it is written or booked
    func testATempBasalPastItsChecksAsTheReleaseCameWritesNothing() {
        makeManager(tempBasalPatch())
        let manager: MedtrumPumpManager = pumpManager
        let held = DispatchSemaphore(value: 0)
        let free = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            manager.commandLock.lock()
            held.signal()
            free.wait()
            // As the release does, holding the lock
            manager.state.isControlReleased = true
            manager.commandLock.unlock()
        }
        held.wait()
        let done = expectation(description: "enactTempBasal")
        let outcome = Locked<PumpManagerError?>(nil)

        manager.enactTempBasal(doseId: UUID(), unitsPerHour: 2.1, for: 30 * Self.minute) { error in
            outcome.value = error
            done.fulfill()
        }
        waitUntil("the command waits for the lock") { manager.isCommandActive }
        free.signal()
        wait(for: [done], timeout: 5)

        XCTAssertTrue(isControlReleased(outcome.value))
        XCTAssertEqual(link.requestedCommands, [])
        XCTAssertNil(manager.state.pendingTempBasal)
        XCTAssertNotEqual(manager.state.basalDose.type, .tempBasal)
        settle()
        XCTAssertTrue(delegate.batches.isEmpty)
    }

    /// The same for a bolus
    func testABolusPastItsChecksAsTheReleaseCameWritesNothing() {
        makeManager(tempBasalPatch())
        let manager: MedtrumPumpManager = pumpManager
        let held = DispatchSemaphore(value: 0)
        let free = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            manager.commandLock.lock()
            held.signal()
            free.wait()
            manager.state.isControlReleased = true
            manager.commandLock.unlock()
        }
        held.wait()
        let done = expectation(description: "enactBolus")
        let outcome = Locked<PumpManagerError?>(nil)

        manager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
            outcome.value = error
            done.fulfill()
        }
        waitUntil("the command waits for the lock") { manager.isCommandActive }
        free.signal()
        wait(for: [done], timeout: 5)

        XCTAssertTrue(isControlReleased(outcome.value))
        XCTAssertEqual(link.requestedCommands, [])
        XCTAssertNil(manager.state.pendingBolus)
        XCTAssertNil(manager.state.bolusDose)
        settle()
        XCTAssertTrue(delegate.batches.isEmpty)
    }
}
