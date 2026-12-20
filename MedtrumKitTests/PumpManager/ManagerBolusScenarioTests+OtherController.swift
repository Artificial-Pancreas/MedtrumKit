import LoopKit
@testable import MedtrumKit
import XCTest

extension ManagerBolusScenarioTests {
    /// The SetBolus of 0.3 U taken over after the app was killed awaiting its answer, on a patch handed off and taken back
    /// - the last contact kept from 10 min before the bolus went out, and a new link since. Its record starts in that span
    /// without the link, and is its own: not another controller's. A bolus record there that is none of ours is.
    func testTheRecordOfOurUnansweredBolusIsNotAnotherControllersAfterATake() throws {
        let started = try takeOverUnansweredBolusAndEndItAtItsDeadline()
        let sentAt = try XCTUnwrap(started?.startDate)
        let state = pumpManager.state
        state.releasedAt = sentAt.addingTimeInterval(-3 * Self.hour)
        state.releasedAtSequence = 800
        state.controlTakenAt = sentAt.addingTimeInterval(-2 * Self.hour)
        state.controlTakenAtSequence = 810
        state.lastContactAt = sentAt.addingTimeInterval(-10 * Self.minute)

        link.deliverFullStatus(notification: "20000138" + "03f700", duringReconnect: true)
        settle()
        XCTAssertEqual(state.unlinkedSpans.count, 1)

        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(
                sequence: 824,
                patchId: 247,
                start: Date.fromMedtrumSeconds(0x17CC_31CB).addingTimeInterval(2),
                amount: 0.3,
                delivered: 0.3
            )
        )
        syncRecords()
        XCTAssertEqual(finals(of: started).last?.deliveredUnits ?? 0, 0.3, accuracy: 0.001)
        assertOneFinal(of: started)
        XCTAssertNil(pumpManager.otherControllerDetectedAt)

        link.notify("20000139" + "03f700")
        settle()
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(
                sequence: 825,
                patchId: 247,
                start: Date.fromMedtrumSeconds(0x17CC_31CB).addingTimeInterval(60),
                amount: 1,
                delivered: 1
            )
        )
        syncRecords()
        XCTAssertEqual(pumpManager.recordStore.records.first { $0.id == 825 }?.outcome, "unmatched")
        XCTAssertNotNil(pumpManager.otherControllerDetectedAt)
    }
}
