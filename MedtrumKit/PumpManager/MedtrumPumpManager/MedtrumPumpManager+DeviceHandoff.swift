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

// MARK: - Release and take

public extension MedtrumPumpManager {
    /// Persisted: a relaunch stays released
    var isControlReleased: Bool {
        state.isControlReleased
    }

    /// Not released, and the link is up. A link that is not the Bluetooth manager - a test's - is taken as up.
    var isControlReady: Bool {
        guard !state.isControlReleased else {
            return false
        }
        return bluetooth?.isConnected ?? true
    }

    /// Releases the patch to another controller: from here on nothing connects to it and nothing is sent to it - every
    /// command fails with `MedtrumConnectError.controlReleased`, writing nothing - and no status is taken, until
    /// `takeControl`. Saved before the link drops (`stateHandOverTimeout` at most), so a relaunch stays released.
    ///
    /// Refused while anything is under way on the patch or waits on it that this controller alone can follow to its end
    /// (`releaseRefusal`): logged, nothing changed - the host reads `isControlReleased` to know. A temp basal of ours
    /// running is no reason: it stays the running basal dose, open, its end to be read from the patch's records after the
    /// take. Nothing of the doses or the records' bookkeeping changes. Not from a delegate call: the hand-over would wait
    /// on it.
    func releaseControl() {
        controlLock.lock()
        defer { controlLock.unlock() }

        guard !state.isControlReleased else {
            log.info("Control of the patch is released already")
            return
        }
        // Not waited for: an operation holding the patch is reason enough to refuse
        guard commandLock.try() else {
            log.warning("Release refused: another operation holds the patch")
            return
        }
        let refusal = doseReportLock.withLock { () -> String? in
            if let refusal = releaseRefusal() {
                return refusal
            }
            state.isControlReleased = true
            state.releasedAt = now()
            state.releasedAtSequence = state.currentSequenceNumber
            state.controlTakenAt = nil
            state.controlTakenAtSequence = nil
            state.takeUpPending = false
            state.loanTempBasalStart = nil
            // The other controller holds it from here: nothing of it is looked for, nor refused
            state.otherControllerDetectedAt = nil
            state.lastContactAt = nil
            state.unlinkedSpans = []
            return nil
        }
        commandLock.unlock()
        if let refusal {
            log.warning("Release refused: \(refusal)")
            return
        }

        awaitsControlReady.value = false
        let running = state.basalDose
        log.info(
            "Control of the patch released at record \(state.releasedAtSequence.map { "#\($0)" } ?? "-"), the running basal " +
                "\(running.type.rawValue) of \(running.startDate)\(running.type == .tempBasal ? ", left open" : "")"
        )
        notifyStateDidChange()
        if !handOverState(until: .now() + Self.stateHandOverTimeout) {
            log.warning("The host did not take the released state within \(Int(Self.stateHandOverTimeout)) s, dropping the link anyway")
        }
        link?.disconnectForRelease()
    }

    /// Takes the patch back - or up, adopted - through the normal connect path, which keeps reconnecting as ever until it
    /// is reached. Readiness follows as `deviceManagerControlDidBecomeReady`, once: at the first status, or the connect,
    /// whichever comes first. Nothing of the doses or the records' bookkeeping changes; the first status naming the newest
    /// record ends the window (`MedtrumPumpState.takeUpPending`).
    ///
    /// Held, after another controller was found to have commanded the patch: commands go out again, and what that one
    /// did so far is no longer looked for - only what another does from here on (`otherControllerFound`).
    func takeControl() {
        let (tookBack, lifted) = controlLock.withLock {
            doseReportLock.withLock { () -> (Bool, Bool) in
                let lifted = state.otherControllerDetectedAt != nil
                state.otherControllerDetectedAt = nil
                if lifted {
                    state.unlinkedSpans = []
                    noteContact()
                }
                guard state.isControlReleased else {
                    return (false, lifted)
                }
                state.isControlReleased = false
                state.controlTakenAt = now()
                state.controlTakenAtSequence = nil
                state.takeUpPending = true
                return (true, lifted)
            }
        }
        if tookBack {
            log.info("Taking control of the patch back")
            notifyStateDidChange()
        } else if lifted {
            log.info("Control taken again after another controller commanded the patch: commands go to it again")
            notifyStateDidChange()
        }

        awaitsControlReady.value = true
        ensureConnectedAndActive(isCommand: false) { error in
            if let error {
                self.log.warning("Take: not connected yet - \(error.localizedDescription)")
                return
            }
            self.controlBecameReady()
        }
    }

    /// Why the patch cannot be released now - nil if it can: something under way on it, or waiting on it, that only this
    /// controller can follow to its end - a command or a read, a dose being sent, running, unconfirmed or waiting on its
    /// record, a temp basal's end to be read, doses held back, a delivery not settled. Holding `commandLock` and
    /// `doseReportLock`.
    internal func releaseRefusal() -> String? {
        if state.patchSessionEnded || state.pumpState.isSetup {
            return "no patch session runs"
        }
        if isCommandActive || isDeactivatingPatch {
            return "a command is in flight"
        }
        if isLoopWaiting {
            return "an operation waits for the link"
        }
        if RecordSyncer.isRunning {
            return "records are being read"
        }
        if state.pendingBolus != nil || earlyBolusCompletion != nil {
            return "a bolus is being sent"
        }
        if state.bolusDose != nil || state.bolusState != .noBolus || bolusFromLastRun != nil {
            return "a bolus runs, or is not settled"
        }
        if state.pendingTempBasal != nil || tempBasalCancelInFlight != nil {
            return "a temp basal is being sent or cancelled"
        }
        if state.unconfirmedTempBasal != nil || state.deliveryIsUncertain {
            return "a delivery is unconfirmed"
        }
        if pendingTempBasalEndStorage != nil || tempBasalEndAwaitingBolus != nil || openTempBasalEndReadAwaitsBolus ||
            tempBasalEndFromLastRun != nil
        {
            return "a temp basal's end waits for its records"
        }
        if state.awaitingRecord.contains(where: { !$0.isFinalized }) {
            return "a dose waits for its record"
        }
        if !state.heldBasalDoses.isEmpty || !heldForUnconfirmedRead.isEmpty || !heldInFlight.isEmpty {
            return "doses are held back"
        }
        if state.uncertainDeliveries.contains(where: { !$0.isSettled }) {
            return "an uncertain delivery is not settled"
        }
        // One window kept: the last loan's records are read before the next begins
        if state.takeUpPending {
            return "the patch was not heard from since control was taken"
        }
        if state.releasedAtSequence != nil, let takenAt = state.controlTakenAtSequence, state.syncedSequenceNumber < takenAt {
            return "the records of the last loan are not read yet"
        }
        return nil
    }

    /// The patch was forced out here while released, or with no status since the take: the loan is over, as if never
    /// released - the next patch is set up and driven here. The host is not told of readiness: there is no patch to drive.
    internal func endLoanWithItsPatch() {
        let ended = controlLock.withLock {
            doseReportLock.withLock { () -> Bool in
                guard state.isControlReleased || state.takeUpPending || state.releasedAt != nil else {
                    return false
                }
                state.isControlReleased = false
                state.releasedAt = nil
                state.controlTakenAt = nil
                state.takeUpPending = false
                state.loanTempBasalStart = nil
                return true
            }
        }
        guard ended else {
            return
        }
        awaitsControlReady.value = false
        log.info("The loan of the patch ended with it")
        notifyStateDidChange()
    }

    /// The link is up and the patch answered: the host is told once per take
    internal func controlBecameReady() {
        var awaited = false
        awaitsControlReady.mutate { waiting in
            awaited = waiting
            waiting = false
        }
        guard awaited, !state.isControlReleased else {
            return
        }
        log.info("Control of the patch is ready")
        pumpDelegate.notify { delegate in
            await delegate?.deviceManagerControlDidBecomeReady(self)
        }
    }
}

// MARK: - The patch while another controller holds it

extension MedtrumPumpManager: ExclusiveDeviceControl {
    /// What a state report carries: the facts of the patch - which one, its state, what it holds - nothing booked
    static let reportedStateKeys: Set<String> = [
        "patchId", "pumpState", "patchSessionEnded", "reservoir", "reservoirReadAt", "battery", "patchActivatedAt"
    ]

    /// When a temp basal or a bolus was found that another controller started while this one held the patch, not its
    /// link - see `MedtrumPumpManager+OtherController.swift`. While set, no command goes to the patch; statuses and
    /// records are read as ever, the link kept. Saved; a take, a release or the end of the patch's session clears it.
    public var otherControllerDetectedAt: Date? {
        state.otherControllerDetectedAt
    }

    /// A patch session runs: none between patches, nor after one ended - forced out, or reported gone by the controller
    /// that holds it (`syncDeviceState`)
    public var hasDevice: Bool {
        doseReportLock.withLock { !state.patchSessionEnded && !state.patchId.isEmpty }
    }

    public func exportStateReport() -> DeviceStateReport {
        let (raw, asOf) = doseReportLock.withLock { (state.rawValue, state.reservoirReadAt ?? state.lastSync) }
        return DeviceStateReport(
            managerIdentifier: pluginIdentifier,
            asOf: asOf,
            state: raw.filter { Self.reportedStateKeys.contains($0.key) }
        )
    }

    /// Only while released, and only facts: the same patch's reservoir - newer than ours - battery and state, set as a
    /// status would but with no alert: the other controller raised them. No patch, or another patch, in the report: the
    /// session ends here as for a forced deactivation, nothing sent, the temp basal of ours left running ended where control
    /// was released (owner decision) - control stays released.
    public func syncDeviceState(from report: DeviceStateReport) async {
        guard report.managerIdentifier == pluginIdentifier else {
            log.warning("State report of \(report.managerIdentifier), not ours: ignored")
            return
        }
        let reported = report.state
        let reportedPatch = reported["patchId"] as? Data ?? Data()
        let reportsPatch = !reportedPatch.isEmpty && !(reported["patchSessionEnded"] as? Bool ?? false)

        let endsSession = doseReportLock.withLock { () -> Bool in
            guard state.isControlReleased else {
                log.warning("State report while control is not released: ignored")
                return false
            }
            guard !state.patchSessionEnded, !state.patchId.isEmpty else {
                return false
            }
            guard reportsPatch, reportedPatch == state.patchId else {
                return true
            }
            if let reservoir = (reported["reservoir"] as? NSNumber)?.doubleValue, let readAt = reported["reservoirReadAt"] as? Date,
               readAt > state.reservoirReadAt ?? .distantPast
            {
                state.noteReservoir(reservoir, at: readAt, patchActivated: true)
            }
            if let battery = (reported["battery"] as? NSNumber)?.doubleValue {
                state.battery = battery
            }
            if let raw = (reported["pumpState"] as? NSNumber)?.uint8Value, let patchState = PatchState(rawValue: raw) {
                state.pumpState = patchState
                if !patchState.isDelivering {
                    state.lastShownNotDeliveringAt = report.asOf
                }
            }
            return false
        }

        if endsSession {
            log.info("State report names \(reportsPatch ? "another patch" : "no patch"): the patch of this session is gone")
            endPatchSessionReportedElsewhere()
        } else {
            notifyStateDidChange()
        }
    }
}
