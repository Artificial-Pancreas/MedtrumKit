import LoopKit

// Another controller commanding the patch while this one holds it.
//
// The patch takes any controller that holds its serial number and session token, over one Bluetooth link at a time, and
// tells nothing of which controller started what. While this controller is linked no other can reach the patch: a temp
// basal or a bolus that started while it held control but not the link - after its last contact, before the first status
// of its next link (`MedtrumPumpState.unlinkedSpans`) - and that matches no command of its own, another controller
// started. Looked for once the patch was handed off - released and taken back, or adopted - while control is held and
// the take's window is over (`looksForOtherController`): in the first status of each link, a temp basal it shows running
// (`checkFullStatusForOtherController`), and in every bolus and temp basal record read, wherever it is read
// (`checkRecordForOtherController`). The records of the loan (`MedtrumPumpState.isInLoanWindow`) and those up to the
// take are the other controller's by right, never looked at.
//
// Found, this controller sends the patch no command until the host takes control again or releases it, or the patch's
// session ends (`otherControllerFound`, `forgetOtherControllerOfOldPatch`); statuses and records are read as ever, and the link kept, so the host sees what the patch did.
//
// Unseen: a cancel, a suspend or a resume - they start no temp basal or bolus; a dose started within
// `otherControllerStartSlack` of the last contact, or `otherControllerEndSlack` before the next link's first status; a temp
// basal record starting on a patch-local half hour - where the patch restarts one running - and a temp basal running from
// there at the rate of ours, within its span; a bolus still delivering at the first status of a link, until its record is
// read; a dose that ended before the link came back, until its record is read - the loop's sync reads a few before it
// hears back, the rest after it, so a command of ours may go out first. And another controller that started nothing since
// this one's last contact: there is nothing to find. A control mark - a temp basal at the scheduled rate kept running
// whenever nothing else runs, so that the other controller always finds one it did not start - would close that last
// window at the cost of commands sent for it alone: not done.
extension MedtrumPumpManager {
    /// How long after the last contact a temp basal or a bolus starts, on our clock, at the earliest, to be another
    /// controller's: a command of ours goes out after the contact its gate noted - after the wait for the host, and the
    /// records of a temp basal it cancels read first - and the patch clock is known to a few seconds only. As far as the
    /// record of a dose of ours whose answer was lost may start from its command (`recordMatchWindow`).
    internal static let otherControllerStartSlack: TimeInterval = recordMatchWindow

    /// How long before the first status of a link a dose starts, on our clock, at the latest, to be another controller's:
    /// the first command of ours on it starts after that status, on the patch clock known to a few seconds
    internal static let otherControllerEndSlack: TimeInterval = unansweredStartSlack

    /// How long a span this controller held control but not the link is kept: its records are read well within that
    internal static let unlinkedSpanRetention: TimeInterval = .hours(24)
    internal static let unlinkedSpansKept = 32

    /// Another controller is looked for: control held, not released, the take's window over, a patch session runs - of a
    /// patch handed off (`MedtrumPumpState.isHandedOff`) - and none found yet. Under `doseReportLock`.
    internal var looksForOtherController: Bool {
        !state.isControlReleased && !state.takeUpPending && !state.patchSessionEnded && state.isHandedOff &&
            state.otherControllerDetectedAt == nil
    }

    /// In touch with the patch now - a full status, a command going out: the last contact, for a patch handed off and
    /// held. Under `doseReportLock`.
    internal func noteContact() {
        guard state.isHandedOff, !state.isControlReleased else {
            return
        }
        state.lastContactAt = now()
    }

    /// A full status, `response` - `firstOfLink`, the first of a new link - before it is taken. The first of a link ends a
    /// span this controller held control but not the link, kept from its last contact up to now; a temp basal it shows
    /// running that started in that span, none of ours, is another controller's. Either way the last contact is now.
    /// Returns whether another controller was found here: the caller tells the host.
    internal func checkFullStatusForOtherController(_ response: SynchronizePacketResponse, firstOfLink: Bool) -> Bool {
        doseReportLock.withLock { () -> Bool in
            defer { noteContact() }
            guard firstOfLink, looksForOtherController, let lastContact = state.lastContactAt else {
                return false
            }
            let span = DateInterval(start: lastContact, end: max(lastContact, now()))
            keepUnlinkedSpan(span)

            guard !response.invalidPayload, !response.truncated, let basal = response.basal, basal.type.isTempBasal(),
                  RecordSyncer.isSamePatch(UInt64(basal.patchId), state.patchId.toUInt64())
            else {
                return false
            }
            let startedAt = patchTimeOnOurClock(basal.startTime, notBefore: .distantPast, notAfter: .distantFuture)
            guard startedAt > span.start.addingTimeInterval(Self.otherControllerStartSlack),
                  !isTempBasalOfOurs(basal, startedAt: startedAt)
            else {
                return false
            }
            return otherControllerFound(
                "the first status of the link shows a \(basal.type) segment running since \(startedAt) - " +
                    "\(basal.startTime) on the patch",
                since: lastContact
            )
        }
    }

    /// Record `sequence`, of a bolus or a temp basal - `kind`, for the log - that started at `start` on the patch clock and
    /// matches no dose of ours: another controller's if it started in a span this controller held control but not the
    /// link (`MedtrumPumpState.unlinkedSpans`). Not one of the loan, nor up to the take or the session start, nor a temp
    /// basal starting on a patch-local half hour - the patch restarts one running there, maybe one of ours ended since.
    /// Under `doseReportLock`; `RecordSyncer.apply` tells the host.
    internal func checkRecordForOtherController(_ sequence: Int, of kind: String, startingAt start: Date, isTempBasal: Bool) {
        guard looksForOtherController, !state.isInLoanWindow(sequence), let sessionStart = state.sessionStartSequence,
              sequence > sessionStart, sequence > state.controlTakenAtSequence ?? sessionStart
        else {
            return
        }
        if isTempBasal, isPatchHalfHour(start) {
            return
        }
        let startedAt = patchTimeOnOurClock(start, notBefore: .distantPast, notAfter: .distantFuture)
        guard let span = state.unlinkedSpans.first(where: { span in
            startedAt > span.start.addingTimeInterval(Self.otherControllerStartSlack) &&
                startedAt < span.end.addingTimeInterval(-Self.otherControllerEndSlack)
        }) else {
            return
        }
        _ = otherControllerFound("record \(sequence), a \(kind) started at \(startedAt) - \(start) on the patch", since: span.start)
    }

    /// Another controller commanded the patch since `lastContact`, `evidence` shows: saved, and from here on no command
    /// goes to the patch (`ensureConnectedAndActive`) until control is taken again (`takeControl`) or released. Statuses
    /// and records are read as ever and the link kept: what the patch does is the host's to see. Nothing of the doses
    /// changes. Returns whether it was found here, not before. Under `doseReportLock`; the caller tells the host.
    private func otherControllerFound(_ evidence: String, since lastContact: Date) -> Bool {
        guard state.otherControllerDetectedAt == nil else {
            return false
        }
        state.otherControllerDetectedAt = now()
        log.warning(
            "Another controller commanded the patch since this one's last contact at \(lastContact): \(evidence) - no " +
                "command goes to the patch until control is taken again"
        )
        return true
    }

    /// Whether `basal`, a temp basal segment the first status of a link shows, started at `startedAt` on our clock, is of
    /// ours: the one running - from its patch start, or restarted by the patch since, at our rate, on a patch-local half
    /// hour or at a profile change, within its span - the one being set, the one whose command went unanswered, or one
    /// that ended. Under `doseReportLock`.
    private func isTempBasalOfOurs(_ basal: BasalData, startedAt: Date) -> Bool {
        let tolerance = RecordSyncer.tempBasalStartTolerance
        let isAtRate = { (rate: Double) -> Bool in
            basal.type == .ABSOLUTE_TEMP && RecordSyncer.steps(basal.rate) == RecordSyncer.steps(rate)
        }

        let dose = state.basalDose
        let running = dose.snapshot
        if dose.type == .tempBasal, !running.isFinished, isAtRate(dose.value) {
            guard let pumpStartTime = running.pumpStartTime else {
                return true
            }
            if abs(basal.startTime.timeIntervalSince(pumpStartTime)) <= tolerance {
                return true
            }
            let slack = Self.otherControllerStartSlack
            if basal.startTime > pumpStartTime, isPatchHalfHour(basal.startTime) || running.recordMatchDisabled,
               startedAt >= dose.startDate.addingTimeInterval(-slack), startedAt <= dose.estimatedEndDate.addingTimeInterval(slack)
            {
                return true
            }
        }
        if let pending = state.pendingTempBasal, isAtRate(pending.unitsPerHour) {
            return true
        }
        if let unconfirmed = state.unconfirmedTempBasal, isAtRate(unconfirmed.value) {
            return true
        }
        return state.awaitingRecord.contains { ended in
            ended.type == .tempBasal && ended.pumpStartTime.map { abs(basal.startTime.timeIntervalSince($0)) <= tolerance } == true
        }
    }

    /// `time`, on the patch clock, is on a patch-local half hour: where the patch restarts a temp basal running - seen at
    /// patch-local midnight and at schedule changes, which are on the half hour
    private func isPatchHalfHour(_ time: Date) -> Bool {
        let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
        return (time.timeIntervalSince1970 + utcOffset).truncatingRemainder(dividingBy: .minutes(30)) == 0
    }

    /// The patch session ends, or a new one starts: what was found or kept to look for another controller is the old
    /// patch's - cleared, so the next patch takes commands. As a session starts, not released, the hand-off of the patch
    /// before goes too (`releasedAt`, `controlTakenAt`): the new patch was not handed off. Under `doseReportLock`.
    internal func forgetOtherControllerOfOldPatch(sessionStarts: Bool) {
        if state.otherControllerDetectedAt != nil {
            log.info("Another controller found on the patch before: cleared with it, commands go to the next patch")
        }
        state.otherControllerDetectedAt = nil
        state.lastContactAt = nil
        state.unlinkedSpans = []
        guard sessionStarts, !state.isControlReleased else {
            return
        }
        state.releasedAt = nil
        state.controlTakenAt = nil
    }

    /// Keeps `span`, dropping those past `unlinkedSpanRetention` and the oldest beyond `unlinkedSpansKept`. Under
    /// `doseReportLock`.
    private func keepUnlinkedSpan(_ span: DateInterval) {
        let oldest = now().addingTimeInterval(-Self.unlinkedSpanRetention)
        var spans = state.unlinkedSpans.filter { $0.end >= oldest }
        spans.append(span)
        state.unlinkedSpans = Array(spans.suffix(Self.unlinkedSpansKept))
    }
}
