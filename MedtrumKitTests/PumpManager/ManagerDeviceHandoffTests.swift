import LoopKit
@testable import MedtrumKit
import XCTest

/// Handing the patch to another controller and taking it back: what the state keeps of it, the export and the adopt,
/// the release and the take, and the gate that keeps a released manager off the patch
final class ManagerDeviceHandoffTests: MedtrumManagerTestCase {
    static let patchId: UInt64 = 0x4D2
    static let handOffKeys = [
        "controlReleased", "releasedAt", "releasedAtSequence", "controlTakenAt", "controlTakenAtSequence", "takeUpPending"
    ]

    private func roundTrip(_ state: MedtrumPumpState) throws -> MedtrumPumpState {
        let data = try PropertyListSerialization.data(fromPropertyList: state.rawValue, format: .binary, options: 0)
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return MedtrumPumpState(rawValue: decoded)
    }

    // MARK: State

    func testAStateSavedWithoutTheHandOffKeysIsNeverReleased() throws {
        let raw = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150).rawValue
        for key in Self.handOffKeys {
            XCTAssertNil(raw[key], "\(key) is saved by a state never handed off")
        }

        let state = try roundTrip(MedtrumPumpState(rawValue: raw))
        XCTAssertFalse(state.isControlReleased)
        XCTAssertNil(state.releasedAt)
        XCTAssertNil(state.releasedAtSequence)
        XCTAssertNil(state.controlTakenAt)
        XCTAssertNil(state.controlTakenAtSequence)
        XCTAssertFalse(state.takeUpPending)
        XCTAssertFalse(MedtrumPumpState(nil).isControlReleased)
        XCTAssertFalse(MedtrumPumpState(nil).takeUpPending)
    }

    func testTheHandOffKeysRoundTripThroughThePropertyList() throws {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        let releasedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let takenAt = releasedAt.addingTimeInterval(Self.hour)
        state.isControlReleased = true
        state.releasedAt = releasedAt
        state.releasedAtSequence = 20
        state.controlTakenAt = takenAt
        state.controlTakenAtSequence = 31
        state.takeUpPending = true

        let restored = try roundTrip(state)
        XCTAssertTrue(restored.isControlReleased)
        XCTAssertEqual(restored.releasedAt, releasedAt)
        XCTAssertEqual(restored.releasedAtSequence, 20)
        XCTAssertEqual(restored.controlTakenAt, takenAt)
        XCTAssertEqual(restored.controlTakenAtSequence, 31)
        XCTAssertTrue(restored.takeUpPending)

        restored.isControlReleased = false
        restored.takeUpPending = false
        let raw = restored.rawValue
        XCTAssertNil(raw["controlReleased"], "not released: not saved")
        XCTAssertNil(raw["takeUpPending"], "not pending: not saved")
    }

    func testAnotherPatchsRecordsForgetTheWindowSequencesButNotTheRelease() {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        let releasedAt = Date.now.addingTimeInterval(-Self.hour)
        state.isControlReleased = true
        state.releasedAt = releasedAt
        state.releasedAtSequence = 20
        state.controlTakenAt = Date.now
        state.controlTakenAtSequence = 25
        state.takeUpPending = true

        state.resetRecordSequence()

        XCTAssertNil(state.releasedAtSequence)
        XCTAssertNil(state.controlTakenAtSequence)
        XCTAssertFalse(state.takeUpPending)
        XCTAssertTrue(state.isControlReleased)
        XCTAssertEqual(state.releasedAt, releasedAt)
        XCTAssertNotNil(state.controlTakenAt)
    }
}
