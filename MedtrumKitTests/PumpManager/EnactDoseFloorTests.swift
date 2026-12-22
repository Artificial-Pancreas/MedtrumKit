import LoopKit
@testable import MedtrumKit
import XCTest

final class EnactDoseFloorTests: MedtrumManagerTestCase {
    private static let patchStart = Date.fromMedtrumSeconds(0x17A8_8697)

    override func setUp() {
        super.setUp()

        let state = activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6)
        alignPatchClock(state, patchTime: Self.patchStart)
        makeManager(state)
    }

    private func assertTempBasal(_ unitsPerHour: Double, step expected: Int, file: StaticString = #filePath, line: UInt = #line) {
        let rate = Double(expected) / 20
        link.script(CommandType.SET_TEMP_BASAL, PatchBytes.segmentAnswer(
            command: CommandType.SET_TEMP_BASAL,
            type: .ABSOLUTE_TEMP,
            rate: rate,
            sequence: 123,
            patchId: 236,
            start: Self.patchStart
        ))
        XCTAssertNil(commandTempBasal(unitsPerHour, duration: .minutes(30)), file: file, line: line)
        settle()

        XCTAssertEqual(link.writes.count, 1, file: file, line: line)
        guard let packet = link.writes.first?.packet as? SetTempBasalPacket else {
            return XCTFail("Expected SetTempBasalPacket, got \(link.writes)", file: file, line: line)
        }
        XCTAssertEqual(steps(of: packet), expected, file: file, line: line)
        XCTAssertEqual(packet.rate, rate, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(pumpManager.state.basalDose.type, .tempBasal, file: file, line: line)
        XCTAssertEqual(pumpManager.state.basalDose.value, rate, accuracy: 1e-9, file: file, line: line)
    }

    private func assertBolus(_ units: Double, step expected: Int, file: StaticString = #filePath, line: UInt = #line) {
        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        XCTAssertNil(commandBolus(units), file: file, line: line)
        settle()

        XCTAssertEqual(link.writes.count, 1, file: file, line: line)
        guard let packet = link.writes.first?.packet as? SetBolusPacket else {
            return XCTFail("Expected SetBolusPacket, got \(link.writes)", file: file, line: line)
        }
        XCTAssertEqual(steps(of: packet), expected, file: file, line: line)
        XCTAssertEqual(packet.bolusAmount, Double(expected) / 20, accuracy: 1e-9, file: file, line: line)
        guard let dose = pumpManager.state.bolusDose else {
            return XCTFail("Expected a bolus dose", file: file, line: line)
        }
        XCTAssertEqual(dose.value, Double(expected) / 20, accuracy: 1e-9, file: file, line: line)
    }

    func testTempBasalBelowFirstStepFloorsToOneStep() {
        assertTempBasal(0.08, step: 1)
    }

    func testTempBasalOffTableFloorsTo22Steps() {
        assertTempBasal(1.13, step: 22)
    }

    func testTempBasalOffTableFloorsTo23Steps() {
        assertTempBasal(1.18, step: 23)
    }

    func testTempBasalOnTableIsUnchanged() {
        assertTempBasal(1.25, step: 25)
    }

    func testBolusOffTableFloorsToOneStep() {
        assertBolus(0.09, step: 1)
    }

    func testBolusOffTableFloorsToTwoSteps() {
        assertBolus(0.14, step: 2)
    }

    func testBolusOnTableIsUnchanged() {
        assertBolus(1.0, step: 20)
    }

    func testBolusBelowMinimumFailsWithoutWrite() {
        let error = commandBolus(0.03)
        guard case let .deviceState(deviceError)? = error, case .isBelowMinimumBolus? = deviceError as? MedtrumConnectError else {
            return XCTFail("Expected isBelowMinimumBolus, got \(String(describing: error))")
        }

        XCTAssertEqual(link.writes.count, 0)
        XCTAssertNil(pumpManager.state.bolusDose)
    }

    func testEveryBasalTableEntryMapsToItself() {
        for (index, rate) in MedtrumPumpManager.onboardingSupportedBasalRates.enumerated() {
            XCTAssertEqual(pumpManager.roundToSupportedBasalRate(unitsPerHour: rate), rate, "rate \(rate)")
            let packet = SetTempBasalPacket(rate: rate, duration: .minutes(30))
            XCTAssertEqual(steps(of: packet), index, "rate \(rate)")
        }
    }
}
