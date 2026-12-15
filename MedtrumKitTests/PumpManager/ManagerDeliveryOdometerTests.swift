import LoopKit
@testable import MedtrumKit
import XCTest

/// The delivered total a host audits a hand-over with (`PumpDeliveryOdometer`), and the loop sync's answer on fresh data
final class ManagerDeliveryOdometerTests: MedtrumManagerTestCase {
    private static let patchId: UInt64 = 300

    private func patchState(initialReservoir: Double?, reservoir: Double, readAt: Date?) -> MedtrumPumpState {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 10, reservoir: reservoir)
        state.initialReservoir = initialReservoir
        state.reservoirReadAt = readAt
        return state
    }

    /// A notification carrying only the reservoir
    private static func reservoirNotification(_ units: Double) -> String {
        let level = UInt64((units / 0.05).rounded()).toData(length: 2)
        return (Data([PatchState.active.rawValue]) + UInt64(MASK_RESERVOIR).toData(length: 2) + level).hexEncodedString()
    }

    private func refresh() -> Bool? {
        completion(of: "refreshDeliveredUnits") { done in
            Task { done(await self.pumpManager.refreshDeliveredUnits()) }
        }
    }

    // MARK: The total

    func testDeliveredUnitsAreTheReservoirUsedInWholePulses() throws {
        let readAt = Date.now.addingTimeInterval(-Self.minute)
        makeManager(patchState(initialReservoir: 200, reservoir: 187.33, readAt: readAt))

        let delivered = try XCTUnwrap(pumpManager.deliveredUnits)
        XCTAssertEqual(delivered.units, 12.65, accuracy: 1e-9, "12.67 U is 253.4 pulses: 253")
        XCTAssertEqual(delivered.at, readAt)
        XCTAssertEqual(pumpManager.deliveryPulseUnits, 0.05)

        pumpManager.state.reservoir = 187.36
        XCTAssertEqual(try XCTUnwrap(pumpManager.deliveredUnits).units, 12.65, accuracy: 1e-9, "252.8 pulses: 253")
    }

    func testDeliveredUnitsNeverGoBelowZero() throws {
        makeManager(patchState(initialReservoir: 150, reservoir: 150.2, readAt: Date.now))

        XCTAssertEqual(try XCTUnwrap(pumpManager.deliveredUnits).units, 0)
    }

    func testNoDeliveredUnitsWithoutAStartingLevelOrARead() {
        makeManager(patchState(initialReservoir: nil, reservoir: 180, readAt: Date.now))
        XCTAssertNil(pumpManager.deliveredUnits)

        makeManager(patchState(initialReservoir: 200, reservoir: 180, readAt: nil))
        XCTAssertNil(pumpManager.deliveredUnits)
    }

    // MARK: The read

    func testEveryStatusWithTheReservoirDatesTheRead() throws {
        makeManager(patchState(initialReservoir: 200, reservoir: 190, readAt: nil))

        let before = Date.now
        link.notify(Self.reservoirNotification(189.5))
        settle()

        let firstRead = try XCTUnwrap(pumpManager.state.reservoirReadAt)
        XCTAssertGreaterThanOrEqual(firstRead, before)
        let delivered = try XCTUnwrap(pumpManager.deliveredUnits)
        XCTAssertEqual(delivered.units, 10.5, accuracy: 1e-9)
        XCTAssertEqual(delivered.at, firstRead)

        // The same level again still moves the read
        let earlier = Date.now.addingTimeInterval(-Self.minute)
        pumpManager.state.reservoirReadAt = earlier
        link.notify(Self.reservoirNotification(189.5))
        settle()

        XCTAssertGreaterThan(try XCTUnwrap(pumpManager.state.reservoirReadAt), earlier)
        XCTAssertEqual(pumpManager.state.reservoir, 189.5, accuracy: 1e-9)
    }

    /// No starting level kept - a state saved without it: the first status takes it, and the total counts from there
    func testTheFirstReadWithNoStartingLevelStartsTheTotal() throws {
        makeManager(patchState(initialReservoir: nil, reservoir: 0, readAt: nil))

        link.notify(Self.reservoirNotification(195))
        settle()

        XCTAssertEqual(pumpManager.state.initialReservoir, 195)
        XCTAssertEqual(try XCTUnwrap(pumpManager.deliveredUnits).units, 0)
    }

    // MARK: Refresh

    func testRefreshCountsOnlyASyncWithALaterRead() {
        let t0 = Date.now
        let t1 = t0.addingTimeInterval(5)

        XCTAssertTrue(MedtrumPumpManager.readReservoirAgain(before: nil, after: t1, synced: t1))
        XCTAssertTrue(MedtrumPumpManager.readReservoirAgain(before: t0, after: t1, synced: t1))
        XCTAssertFalse(MedtrumPumpManager.readReservoirAgain(before: t0, after: t0, synced: t1), "the read did not move")
        XCTAssertFalse(MedtrumPumpManager.readReservoirAgain(before: t0, after: t1, synced: nil), "the sync failed")
        XCTAssertFalse(MedtrumPumpManager.readReservoirAgain(before: nil, after: nil, synced: t1), "no read")
    }

    func testRefreshReadsNothingWithoutAPatchSession() {
        makeManager(MedtrumPumpState(nil))

        XCTAssertEqual(refresh(), false)
        XCTAssertEqual(link.connects, 0)
    }

    /// In the simulator the sync never touches the link, and completes with no date: a read, but no sync to count
    func testRefreshInTheSimulatorReadsTheReservoirAndReportsNoSync() throws {
        let earlier = Date.now.addingTimeInterval(-10 * Self.minute)
        makeManager(patchState(initialReservoir: 200, reservoir: 150, readAt: earlier))

        XCTAssertEqual(refresh(), false)
        settle()

        XCTAssertGreaterThan(try XCTUnwrap(pumpManager.state.reservoirReadAt), earlier)
        XCTAssertEqual(link.connects, 0)
    }

    // MARK: Bolus under way

    func testBolusUnderWayEndsAtIsOurRunningBolusEnd() {
        makeManager(patchState(initialReservoir: 200, reservoir: 150, readAt: Date.now))
        XCTAssertNil(pumpManager.bolusUnderWayEndsAt)

        let bolus = UnfinalizedDose(doseId: UUID(), units: 2, duration: 80, activationType: .manualNoRecommendation, insulinType: nil)
        pumpManager.state.bolusDose = bolus
        XCTAssertEqual(pumpManager.bolusUnderWayEndsAt, bolus.estimatedEndDate)

        bolus.finish(.completed, deliveredUnits: 2, endedAt: Date.now)
        XCTAssertNil(pumpManager.bolusUnderWayEndsAt, "it ended")

        pumpManager.state.bolusDose = nil
    }

    // MARK: Saved state

    func testTheReadSurvivesTheSavedState() throws {
        let readAt = Date.now.addingTimeInterval(-Self.minute)
        makeManager(patchState(initialReservoir: 200, reservoir: 187.35, readAt: readAt))

        try restart(from: pumpManager.rawState)

        XCTAssertEqual(pumpManager.state.reservoirReadAt, readAt)
        let delivered = try XCTUnwrap(pumpManager.deliveredUnits)
        XCTAssertEqual(delivered.units, 12.65, accuracy: 1e-9)
        XCTAssertEqual(delivered.at, readAt)
    }

    func testAStateSavedWithoutTheReadLoads() throws {
        let state = patchState(initialReservoir: 200, reservoir: 187.35, readAt: Date.now)
        var raw = state.rawValue
        XCTAssertNotNil(raw.removeValue(forKey: "reservoirReadAt"))

        try restart(from: raw)

        XCTAssertNil(pumpManager.state.reservoirReadAt)
        XCTAssertEqual(pumpManager.state.reservoir, 187.35, accuracy: 1e-9)
        XCTAssertEqual(pumpManager.state.initialReservoir, 200)
        XCTAssertNil(pumpManager.deliveredUnits, "unknown until the next status with the reservoir")
        XCTAssertNil(MedtrumPumpState(nil).rawValue["reservoirReadAt"], "none saved without a read")
    }

    // MARK: Loop sync on fresh data

    func testLoopSyncOfFreshDataHandsBackTheLastSync() {
        let state = patchState(initialReservoir: 200, reservoir: 150, readAt: Date.now)
        let lastSync = state.lastSync
        makeManager(state)

        let synced: Date?? = completion(of: "ensureCurrentPumpData") { done in
            self.pumpManager.ensureCurrentPumpData(completion: done)
        }

        XCTAssertEqual(synced, .some(lastSync))
        XCTAssertEqual(link.connects, 0)
    }

    func testLoopSyncWithNoPatchHandsBackNothing() {
        makeManager(MedtrumPumpState(nil))

        let synced: Date?? = completion(of: "ensureCurrentPumpData") { done in
            self.pumpManager.ensureCurrentPumpData(completion: done)
        }

        XCTAssertEqual(synced, .some(nil))
    }
}
