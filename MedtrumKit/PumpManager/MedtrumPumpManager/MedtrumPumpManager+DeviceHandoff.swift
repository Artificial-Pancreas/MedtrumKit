import LoopKit

// Handing the patch to another controller - an app on Apple Watch, say - and taking it back.
//
// The patch takes any controller that holds its serial number and session token, over one Bluetooth link at a time. The
// export carries those, what the patch is, its settings and the facts of its session - never what this controller books
// doses with (`exportedStateKeys`). The adopter starts that bookkeeping afresh and takes up the patch's records at its
// first status (`MedtrumPumpState.takeUpPending`): every record before is the other controller's.

extension MedtrumPumpManager: PluginConfigurationSharing {
    /// What an export carries - an allow-list: keys, identity, the session, the patch clock, what the patch holds, and the
    /// settings. Not the doses and the records' bookkeeping, which are this controller's own; not what is derived from
    /// these or local to this controller - its Bluetooth handle (`localState`), its hand-off state, its last sync, which
    /// would have the adopter skip its first.
    static let exportedStateKeys: Set<String> = [
        "isOnboarded", "pumpSN", "sessionToken", "patchId", "deviceType", "swVersion",
        "patchActivatedAt", "pumpState", "patchSessionEnded", "previousPatch",
        "pumpTime", "pumpTimeSyncedAt", "patchUTCOffset",
        "reservoir", "reservoirReadAt", "initialReservoir", "battery",
        "basalSchedule", "insulinType", "lowReservoirWarning", "maxHourlyInsulin", "maxDailyInsulin", "alarmSetting",
        "expiryMode", "notificationAfterActivation"
    ]

    /// Read as the host saves the state: nothing of this controller's state changes
    public func exportConfiguration() -> SharedPluginConfiguration {
        let (raw, asOf) = doseReportLock.withLock { (state.rawValue, state.reservoirReadAt ?? state.lastSync) }
        return SharedPluginConfiguration(
            managerIdentifier: pluginIdentifier,
            asOf: asOf,
            state: raw.filter { Self.exportedStateKeys.contains($0.key) }
        )
    }

    /// The state a manager adopting `configuration` starts from, taking control at `now` - nil for an export that drives
    /// no patch: another plugin's, one with no serial, token or patch id, or with no session running. Only the keys an
    /// export carries are read. Nothing of the doses or the records is known: the running basal stands in as the schedule
    /// until the first status says what runs, and the session starts there - explicitly 0 until then, when no record is
    /// read yet (`StateSyncer`).
    static func adoptedState(
        from configuration: SharedPluginConfiguration,
        localState: [String: Any]?,
        at now: Date = Date.now
    ) -> MedtrumPumpState? {
        guard configuration.managerIdentifier == "Medtrum" else {
            return nil
        }

        let state = MedtrumPumpState(rawValue: configuration.state.filter { exportedStateKeys.contains($0.key) })
        guard !state.pumpSN.isEmpty, !state.sessionToken.isEmpty, !state.patchId.isEmpty, !state.patchSessionEnded,
              !state.pumpState.isSetup
        else {
            return nil
        }

        state.peripheralIdentifier = handle(in: localState, forPumpSN: state.pumpSN)
        state.sessionStartSequence = 0
        state.controlTakenAt = now
        state.takeUpPending = true
        return state
    }

    /// This device's Bluetooth handle for the patch's base - never in the export
    public var localState: [String: Any]? {
        guard let identifier = state.peripheralIdentifier else {
            return nil
        }
        return ["pumpSN": state.pumpSN, "peripheralIdentifier": identifier.uuidString]
    }

    /// The handle `localState` kept, if it is for the base with `pumpSN`
    static func handle(in localState: [String: Any]?, forPumpSN pumpSN: Data) -> UUID? {
        guard let localState, localState["pumpSN"] as? Data == pumpSN else {
            return nil
        }
        return (localState["peripheralIdentifier"] as? String).flatMap(UUID.init(uuidString:))
    }

    /// No handle here for the base: taking control means scanning for it, which works in the foreground only
    public static func takeControlNeedsSearch(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> Bool {
        handle(in: localState, forPumpSN: configuration.state["pumpSN"] as? Data ?? Data()) == nil
    }
}
