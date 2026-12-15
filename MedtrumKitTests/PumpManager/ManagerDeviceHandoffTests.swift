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

    /// What this controller books doses and reads records with: none of it may travel
    static let bookkeepingKeys = [
        "pendingBolus", "pendingTempBasal", "heldBasalDoses", "awaitingRecord", "uncertainDeliveries", "unconfirmedTempBasal",
        "bolusesFinalWithoutRecord", "answeredBolusRecords", "unmatchedBolusRecords", "possibleBolusRecords",
        "releasedBolusBacklogRecord", "skippedRecordSequences", "loopWatermark", "basalDoseIsPlaceholder",
        "syncedSequenceNumber", "sequenceConfirmedAt", "currentSequenceNumber", "sessionStartSequence",
        "activationSentAt", "lastShownNotDeliveringAt", "bolusDose", "basalDose"
    ]

    static let pumpSN = Data([0x28, 0xD8, 0x12, 0x4A])

    /// A patch this controller runs, paired, its settings set
    func sharedPatchState() -> MedtrumPumpState {
        let state = activePatchState(patchId: Self.patchId, scheduledRate: 0.5, sequence: 20, reservoir: 150)
        state.pumpSN = Self.pumpSN
        state.sessionToken = Data([1, 2, 3, 4])
        state.backupSessionToken = Data([5, 6, 7, 8])
        state.peripheralIdentifier = UUID()
        state.reservoirReadAt = Date.now.addingTimeInterval(-Self.minute)
        state.maxHourlyInsulin = 15
        state.maxDailyInsulin = 80
        state.lowReservoirWarning = 20
        state.insulinType = .fiasp
        return state
    }

    /// Fills in the running manager's bookkeeping - as it is mid-patch - without anything acting on it
    func fillBookkeeping() {
        let state = pumpManager.state
        state.syncedSequenceNumber = 18
        state.sequenceConfirmedAt = Date.now
        state.skippedRecordSequences = [7]
        state.answeredBolusRecords = [12]
        state.sessionStartSequence = 3
        state.unmatchedBolusRecords = [9]
        state.lastShownNotDeliveringAt = Date.now
        state.activationSentAt = Date.now
        state.loopWatermark = Date.now
        state.basalDose = runningTempBasal(rate: 1.2, startedAgo: 10 * Self.minute, duration: 30 * Self.minute)
        state.unconfirmedTempBasal = runningTempBasal(rate: 0.8, startedAgo: Self.minute, duration: 30 * Self.minute)
        state.mutateAwaitingRecord { $0.append(self.runningTempBasal(rate: 2, startedAgo: Self.hour, duration: 30 * Self.minute)) }
        state.releasedAt = Date.now.addingTimeInterval(-Self.hour)
        state.releasedAtSequence = 15
        state.controlTakenAt = Date.now
        state.controlTakenAtSequence = 17
    }

    /// A status naming `sequence` the newest record the patch has written
    func notifyNewestRecord(_ sequence: Int) {
        let storage = UInt64(sequence).toData(length: 2) + (Self.patchId & 0xFFFF).toData(length: 2)
        link.notify("200001" + storage.hexEncodedString())
        settle()
    }

    private func roundTrip(_ configuration: SharedPluginConfiguration) throws -> SharedPluginConfiguration {
        let data = try PropertyListSerialization.data(fromPropertyList: configuration.rawValue, format: .binary, options: 0)
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return try XCTUnwrap(SharedPluginConfiguration(rawValue: decoded))
    }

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

    // MARK: Export and adopt

    func testTheExportCarriesTheKeysTheSessionAndTheSettingsAndNoneOfTheBookkeeping() throws {
        let source = sharedPatchState()
        makeManager(source)
        fillBookkeeping()
        settle()
        let keysBefore = Set(pumpManager.state.rawValue.keys)
        let updatesBefore = delegate.stateUpdates

        let export = try roundTrip(pumpManager.exportConfiguration())

        XCTAssertEqual(export.managerIdentifier, "Medtrum")
        XCTAssertEqual(export.asOf, source.reservoirReadAt)
        XCTAssertTrue(Set(export.state.keys).isSubset(of: MedtrumPumpManager.exportedStateKeys))
        let local = ["peripheralIdentifier", "backupSessionToken", "lastSync", "basalState"]
        for key in Self.bookkeepingKeys + Self.handOffKeys + local {
            XCTAssertNil(export.state[key], "\(key) is exported")
        }
        XCTAssertEqual(export.state["pumpSN"] as? Data, Self.pumpSN)
        XCTAssertEqual(export.state["sessionToken"] as? Data, Data([1, 2, 3, 4]))
        XCTAssertEqual(export.state["patchId"] as? Data, Self.patchId.toData(length: 4))
        XCTAssertEqual(export.state["patchActivatedAt"] as? Date, source.patchActivatedAt)
        XCTAssertEqual(export.state["pumpState"] as? PatchState.RawValue, PatchState.active.rawValue)
        XCTAssertEqual(export.state["patchSessionEnded"] as? Bool, false)
        XCTAssertEqual(export.state["maxHourlyInsulin"] as? Double, 15)
        XCTAssertEqual(export.state["maxDailyInsulin"] as? Double, 80)
        XCTAssertEqual(export.state["initialReservoir"] as? Double, 200)
        XCTAssertNotNil(export.state["basalSchedule"])
        XCTAssertNotNil(export.state["pumpTime"])

        // Read, not copied and cleared: nothing of the exporter changed, nor was the host told of anything
        settle()
        XCTAssertEqual(Set(pumpManager.state.rawValue.keys), keysBefore)
        XCTAssertEqual(pumpManager.state.answeredBolusRecords, [12])
        XCTAssertEqual(pumpManager.state.awaitingRecord.count, 1)
        XCTAssertEqual(pumpManager.state.basalDose.type, .tempBasal)
        XCTAssertNotNil(pumpManager.state.peripheralIdentifier)
        XCTAssertEqual(delegate.stateUpdates, updatesBefore)
    }

    func testTheAdopterStartsItsBookkeepingAfreshAtTheAdoptPoint() throws {
        let source = sharedPatchState()
        makeManager(source)
        fillBookkeeping()
        let takenAt = Date.now

        let adopted = try XCTUnwrap(MedtrumPumpManager.adoptedState(
            from: roundTrip(pumpManager.exportConfiguration()),
            localState: nil,
            at: takenAt
        ))

        XCTAssertEqual(adopted.pumpSN, Self.pumpSN)
        XCTAssertEqual(adopted.sessionToken, Data([1, 2, 3, 4]))
        XCTAssertEqual(adopted.patchId, Self.patchId.toData(length: 4))
        XCTAssertEqual(adopted.pumpState, .active)
        XCTAssertFalse(adopted.patchSessionEnded)
        XCTAssertEqual(adopted.patchActivatedAt, source.patchActivatedAt)
        XCTAssertEqual(adopted.maxHourlyInsulin, 15)
        XCTAssertEqual(adopted.insulinType, .fiasp)
        XCTAssertEqual(adopted.basalSchedule.entries.map(\.rate), [0.5])
        XCTAssertTrue(adopted.backupSessionToken.isEmpty)
        XCTAssertNil(adopted.peripheralIdentifier, "no handle kept here")

        // Taken at the adopt point, the patch taken up at its first status
        XCTAssertFalse(adopted.isControlReleased)
        XCTAssertEqual(adopted.controlTakenAt, takenAt)
        XCTAssertTrue(adopted.takeUpPending)
        XCTAssertNil(adopted.controlTakenAtSequence)
        XCTAssertNil(adopted.releasedAt)
        XCTAssertNil(adopted.releasedAtSequence)
        XCTAssertEqual(adopted.sessionStartSequence, 0, "explicit: not the released driver's unknown start")

        // Nothing of the exporter's doses or records
        XCTAssertEqual(adopted.currentSequenceNumber, 0)
        XCTAssertEqual(adopted.syncedSequenceNumber, 0)
        XCTAssertNil(adopted.sequenceConfirmedAt)
        XCTAssertTrue(adopted.skippedRecordSequences.isEmpty)
        XCTAssertTrue(adopted.answeredBolusRecords.isEmpty)
        XCTAssertTrue(adopted.unmatchedBolusRecords.isEmpty)
        XCTAssertTrue(adopted.bolusesFinalWithoutRecord.isEmpty)
        XCTAssertTrue(adopted.possibleBolusRecords.isEmpty)
        XCTAssertNil(adopted.releasedBolusBacklogRecord)
        XCTAssertNil(adopted.pendingBolus)
        XCTAssertNil(adopted.pendingTempBasal)
        XCTAssertTrue(adopted.heldBasalDoses.isEmpty)
        XCTAssertNil(adopted.bolusDose)
        XCTAssertNil(adopted.unconfirmedTempBasal)
        XCTAssertTrue(adopted.awaitingRecord.isEmpty)
        XCTAssertTrue(adopted.uncertainDeliveries.isEmpty)
        XCTAssertTrue(adopted.basalDoseIsPlaceholder)
        XCTAssertNotEqual(adopted.basalDose.type, .tempBasal)
        XCTAssertNil(adopted.loopWatermark)
        XCTAssertNil(adopted.activationSentAt)
        XCTAssertNil(adopted.lastShownNotDeliveringAt)
        XCTAssertEqual(adopted.lastSync, .distantPast, "its first loop syncs")

        // Taking it over at launch has nothing to report
        makeManager(adopted)
        settle()
        XCTAssertTrue(delegate.batches.isEmpty)
        XCTAssertTrue(delegate.errors.isEmpty)
        XCTAssertTrue(delegate.alerts.isEmpty)
        XCTAssertEqual(link.writes.count, 0)
    }

    func testTheRecordsUpToTheAdoptersFirstStatusAreTheOtherControllersAndNeverToldOf() throws {
        makeManager(sharedPatchState())
        makeManager(try XCTUnwrap(MedtrumPumpManager.adoptedState(from: pumpManager.exportConfiguration(), localState: nil)))
        let start = pumpManager.state.pumpTime.addingTimeInterval(-10 * Self.minute)

        // Its first status: the other controller's two boluses written
        notifyNewestRecord(2)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, 2)
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 2)
        XCTAssertFalse(pumpManager.state.takeUpPending)

        link.script(CommandType.GET_RECORD, PatchBytes.bolusRecord(sequence: 1, patchId: Self.patchId, start: start, amount: 1, delivered: 1))
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 2, patchId: Self.patchId, start: start.addingTimeInterval(120), amount: 0.5, delivered: 0.5)
        )
        syncRecords()
        XCTAssertEqual(pumpManager.state.syncedSequenceNumber, 2)
        XCTAssertTrue(delegate.alerts.isEmpty, "the other controller's: not told of")

        // Past it, a bolus no dose of this controller's matches is told of as ever
        notifyNewestRecord(3)
        XCTAssertEqual(pumpManager.state.sessionStartSequence, 2, "taken up once")
        XCTAssertEqual(pumpManager.state.controlTakenAtSequence, 2)
        link.script(
            CommandType.GET_RECORD,
            PatchBytes.bolusRecord(sequence: 3, patchId: Self.patchId, start: start.addingTimeInterval(300), amount: 0.7, delivered: 0.7)
        )
        syncRecords()
        XCTAssertEqual(delegate.alerts.map(\.identifier.alertIdentifier).filter { $0.hasPrefix("com.nightscout.medtrumkit.bolus-not-counted") }.count, 1)
    }

    func testAnExportThatDrivesNoPatchIsNotAdopted() {
        makeManager(sharedPatchState())
        let export = pumpManager.exportConfiguration()
        func changed(_ change: (inout [String: Any]) -> Void) -> SharedPluginConfiguration {
            var state = export.state
            change(&state)
            return SharedPluginConfiguration(managerIdentifier: export.managerIdentifier, asOf: export.asOf, state: state)
        }

        XCTAssertNotNil(MedtrumPumpManager.adoptedState(from: export, localState: nil))
        // Each refused before a manager is made
        let other = SharedPluginConfiguration(managerIdentifier: "Omnipod", asOf: export.asOf, state: export.state)
        XCTAssertNil(MedtrumPumpManager(adopting: other, localState: nil))
        XCTAssertNil(MedtrumPumpManager(adopting: changed { $0["pumpSN"] = nil }, localState: nil))
        XCTAssertNil(MedtrumPumpManager(adopting: changed { $0["sessionToken"] = Data() }, localState: nil))
        XCTAssertNil(MedtrumPumpManager(adopting: changed { $0["patchId"] = Data() }, localState: nil))
        XCTAssertNil(MedtrumPumpManager(adopting: changed { $0["patchSessionEnded"] = true }, localState: nil))
        XCTAssertNil(MedtrumPumpManager(adopting: changed { $0["pumpState"] = PatchState.primed.rawValue }, localState: nil))
    }

    func testTheBluetoothHandleStaysLocalAndIsTakenForTheSameBaseOnly() throws {
        let source = sharedPatchState()
        let handle = UUID()
        source.peripheralIdentifier = handle
        makeManager(source)

        let local = try XCTUnwrap(pumpManager.localState)
        XCTAssertEqual(local["peripheralIdentifier"] as? String, handle.uuidString)
        let export = pumpManager.exportConfiguration()
        XCTAssertNil(export.state["peripheralIdentifier"])

        XCTAssertEqual(MedtrumPumpManager.adoptedState(from: export, localState: local)?.peripheralIdentifier, handle)
        XCTAssertFalse(MedtrumPumpManager.takeControlNeedsSearch(adopting: export, localState: local))

        let otherBase: [String: Any] = ["pumpSN": Data([9, 9, 9, 9]), "peripheralIdentifier": UUID().uuidString]
        XCTAssertNil(MedtrumPumpManager.adoptedState(from: export, localState: otherBase)?.peripheralIdentifier)
        XCTAssertTrue(MedtrumPumpManager.takeControlNeedsSearch(adopting: export, localState: otherBase))
        XCTAssertTrue(MedtrumPumpManager.takeControlNeedsSearch(adopting: export, localState: nil))
    }
}
