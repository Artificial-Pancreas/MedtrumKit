import LoopKit
@testable import MedtrumKit
import XCTest

/// Keeps every connect waiting until the test completes it; writes go to the fake link
private final class HeldConnectLink: MedtrumLink {
    private let link: FakeMedtrumLink
    private let pending = Locked<[(MedtrumConnectError?) -> Void]>([])

    init(_ link: FakeMedtrumLink) {
        self.link = link
    }

    weak var pumpManager: MedtrumPumpManager? {
        didSet { link.pumpManager = pumpManager }
    }

    var pendingConnects: [(MedtrumConnectError?) -> Void] {
        pending.value
    }

    func ensureConnected(_ completion: @escaping (MedtrumConnectError?) -> Void) {
        pending.mutate { $0.append(completion) }
    }

    func write(_ packet: any MedtrumBasePacketProtocol, timeout: TimeInterval?) -> MedtrumWriteResult<Any> {
        link.write(packet, timeout: timeout)
    }

    func disconnect(force: Bool) {
        link.disconnect(force: force)
    }

    func disconnectForRelease() {
        link.disconnectForRelease()
    }
}

final class EnactBolusTests: MedtrumManagerTestCase {
    private var connects: HeldConnectLink!
    private var manager: MedtrumPumpManager!

    override func setUp() {
        super.setUp()

        connects = HeldConnectLink(link)
        let state = activePatchState(patchId: 236, scheduledRate: 0.6, sequence: 122, reservoir: 168.6)
        alignPatchClock(state, patchTime: Date.fromMedtrumSeconds(0x17A8_8697))
        manager = MedtrumPumpManager(state: state, link: connects)
        manager.pumpManagerDelegate = delegate
    }

    override func tearDown() {
        drainHost(manager)
        manager.stopBackgroundReads()
        manager = nil
        connects = nil

        super.tearDown()
    }

    private func waitForConnects(_ count: Int) {
        let predicate = NSPredicate { _, _ in self.connects.pendingConnects.count == count }
        wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 5)
    }

    private func completeConnect(_ index: Int) {
        let connect = connects.pendingConnects[index]
        DispatchQueue.global().async { connect(nil) }
    }

    func testSecondBolusWhileFirstIsBeingSentIsRejectedAndFirstIsKept() {
        let first = expectation(description: "first bolus")
        manager.enactBolus(doseId: UUID(), units: 2.8, activationType: .manualNoRecommendation) { error in
            XCTAssertNil(error)
            first.fulfill()
        }

        waitForConnects(1)

        let second = expectation(description: "second bolus")
        manager.enactBolus(doseId: UUID(), units: 0.3, activationType: .automatic) { error in
            guard case let .deviceState(deviceError)? = error,
                  case .isBolussing? = deviceError as? MedtrumConnectError
            else {
                XCTFail("Expected isBolussing, got \(String(describing: error))")
                return second.fulfill()
            }
            second.fulfill()
        }
        waitForConnects(2)

        // The second one's connect completes while the first is being written
        link.script(CommandType.SET_BOLUS, .fragments(["0f13280000007b00ec009786a8178900"])) { [unowned self] in
            completeConnect(1)
            Thread.sleep(forTimeInterval: 0.3)
        }
        completeConnect(0)
        wait(for: [first, second], timeout: 5)

        XCTAssertEqual(link.writtenCommands, [CommandType.SET_BOLUS])
        XCTAssertEqual(manager.state.bolusDose?.value, 2.8)
        XCTAssertEqual(manager.state.bolusState, .inProgress)
    }

    func testFailedBolusReleasesTheClaimWithoutRecordingADose() {
        link.script(CommandType.SET_BOLUS, .failure(.invalidResponse(code: 8)))
        let failed = expectation(description: "failed bolus")
        manager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
            XCTAssertNotNil(error)
            failed.fulfill()
        }
        waitForConnects(1)
        completeConnect(0)
        wait(for: [failed], timeout: 5)
        XCTAssertNil(manager.state.bolusDose)
        XCTAssertNil(manager.state.pendingBolus)

        link.script(CommandType.SET_BOLUS, fragments: "0f13280000007b00ec009786a8178900")
        let retried = expectation(description: "retried bolus")
        manager.enactBolus(doseId: UUID(), units: 1, activationType: .manualNoRecommendation) { error in
            XCTAssertNil(error)
            retried.fulfill()
        }
        waitForConnects(2)
        completeConnect(1)
        wait(for: [retried], timeout: 5)
        XCTAssertEqual(manager.state.bolusDose?.value, 1)
    }
}
