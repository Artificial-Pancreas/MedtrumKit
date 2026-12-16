import LoopKit

/// Control taken back after a release: what the other controller did meanwhile - its doses, its suspends and resumes, its
/// temp basals - the host has from that controller's reports. Nothing of it is reported from here, nor are its records
/// matched or told of (`MedtrumPumpState.isInLoanWindow`). The one exception is the temp basal of ours left running at
/// the release: it goes final from its own record, read as the first status after the take shows it no longer running
/// (`endTempBasalOpenAtRelease`).
extension MedtrumPumpManager {
    /// What a status after the take did with the basal the release left in place
    enum BasalAfterLoan: Equatable {
        /// Put in place as the status shows it, as the host has it from the other controller: nothing reported - the
        /// temp basal of ours left running at the release ended, its records to be read (`endedTempBasal`)
        case reconciled(endedTempBasal: Bool)
        /// The temp basal of ours left running no longer runs, and no status named the newest record since the take: it
        /// waits for one, nothing of this status's basal taken
        case waits
    }

    /// How many records are read for the temp basal of ours left running at the release, as it is ended after the take:
    /// the other controller's boluses while it ran come first, and its own after them
    internal static let loanEndMaxRecords = 2 * tempBasalEndMaxRecords

    /// Whether `ending` is that of the temp basal of ours left running at the release - see `endTempBasalOpenAtRelease`
    internal func isLoanEnd(_ ending: TempBasalEnd) -> Bool {
        doseReportLock.withLock {
            state.loanTempBasalStart.map { abs($0.timeIntervalSince(ending.dose.startDate)) < 1 } ?? false
        }
    }

    /// A status after control was taken back, `response`, received at `receivedAt`, while the basal in place is still
    /// the one the release left: nil if it shows that one running still - or says nothing of the basal, or of when what
    /// it shows started - and the status is taken as ever.
    ///
    /// Otherwise what it shows, started since the release, is the other controller's doing: put in place unreported, as a
    /// placeholder (`MedtrumPumpState.basalDoseIsPlaceholder`) - the schedule, a suspend, or a temp basal of the other
    /// controller's, the schedule standing in. A temp basal of ours left running ends as it does, whenever it started
    /// (`endTempBasalOpenAtRelease`).
    internal func reconcileBasalAfterLoan(_ response: SynchronizePacketResponse, receivedAt: Date) -> BasalAfterLoan? {
        doseReportLock.withLock { () -> BasalAfterLoan? in
            guard let releasedAt = state.releasedAt, let takenAt = state.controlTakenAt, takenAt >= releasedAt,
                  !state.isControlReleased, !state.patchSessionEnded
            else {
                return nil
            }
            let dose = state.basalDose
            let running = dose.snapshot
            let ourTempBasal = dose.type == .tempBasal && !running.isFinished
            // Put in place since the release - by an earlier status, or a command since the take
            guard dose.startDate < releasedAt, dose.type != .tempBasal || ourTempBasal else {
                return nil
            }

            let basal = response.basal
            let halted = response.state.isDeliveryHalted || basal.map { $0.type.isSuspendedByPump() } == true
            guard halted || basal != nil else {
                return nil
            }

            if ourTempBasal, !halted, let basal, basal.type == .ABSOLUTE_TEMP,
               RecordSyncer.steps(basal.rate) == RecordSyncer.steps(dose.value), let pumpStartTime = running.pumpStartTime
            {
                let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
                if abs(basal.startTime.timeIntervalSince(pumpStartTime)) <= RecordSyncer.tempBasalStartTolerance ||
                    (basal.startTime > pumpStartTime && Self.isPatchMidnight(basal.startTime, utcOffset: utcOffset))
                {
                    return nil
                }
            }

            // When what it shows started, on the patch clock - unknown for a halt that says nothing of it
            let patchStart = halted ? (response.suspendTime ?? basal.flatMap { $0.type.isSuspendedByPump() ? $0.startTime : nil }) :
                basal?.startTime
            let shownStart = patchStart.map { patchTimeOnOurClock($0, notBefore: .distantPast, notAfter: receivedAt) }
            // Started since the take: ours to follow as ever
            if let shownStart, shownStart >= takenAt {
                return nil
            }

            if !ourTempBasal {
                // Unknown, or what ran at the release: taken as ever
                guard let shownStart, shownStart >= releasedAt.addingTimeInterval(-Self.recordMatchWindow) else {
                    return nil
                }
            } else if state.controlTakenAtSequence == nil || pendingTempBasalEndStorage != nil {
                log.info(
                    "Status shows the temp basal of \(dose.startDate) left running at the release no longer running: ended once " +
                        "a status names the newest record"
                )
                return .waits
            }

            var floor = max(releasedAt, Self.earliestAfter(dose))
            if ourTempBasal {
                floor = max(floor, endTempBasalOpenAtRelease(dose, releasedAt: releasedAt))
            }
            let start = max(shownStart ?? receivedAt, floor)

            let next: UnfinalizedDose
            if halted {
                next = UnfinalizedDose(suspendStartTime: start)
                state.basalDose = next
                state.basalState = .suspended
            } else if let basal, basal.type.isTempBasal() {
                next = UnfinalizedDose(basalRate: state.currentBaseBasalRate, insulinType: state.insulinType, startDate: start)
                state.basalDose = next
                state.basalState = .tempBasal
            } else {
                next = UnfinalizedDose(basalRate: state.currentBaseBasalRate, insulinType: state.insulinType, startDate: start)
                if let basal {
                    _ = next.setPumpStartTime(basal.startTime)
                }
                state.basalDose = next
                state.basalState = .active
            }
            state.basalDoseIsPlaceholder = true
            if let basal {
                noteSegmentStart(basal.startTime)
            }
            log.info(
                "Status after the take shows \(halted ? "a suspend" : basal.map { "a \($0.type) segment" } ?? "-") since " +
                    "\(start), the other controller's: in place, not reported"
            )
            return .reconciled(endedTempBasal: ourTempBasal)
        }
    }

    /// `dose`, the temp basal of ours left running at the release, ran during the loan and no longer does: ended where
    /// control was released - where it is booked if its record is not found (owner decision) - and kept waiting on its
    /// records, read up to the newest one known, from the next one to read on: its own is the first temp basal record at its
    /// rate starting on its patch start, and those after it across patch-local midnight (`loanTempBasalParts`). Returns
    /// where it ended. Under `doseReportLock`; the caller replaces `state.basalDose` and has the records read.
    private func endTempBasalOpenAtRelease(_ dose: UnfinalizedDose, releasedAt: Date) -> Date {
        let endedAt = max(Self.earliestAfter(dose), min(releasedAt, dose.estimatedEndDate))
        dose.finish(endedAt >= dose.estimatedEndDate ? .completed : .cancelled, endedAt: endedAt, at: now())
        let lastRecord = max(state.currentSequenceNumber, state.controlTakenAtSequence ?? 0)
        dose.noteEndRead(lastRecord: lastRecord, patchEnd: nil)
        state.mutateAwaitingRecord { doses in
            guard !doses.contains(where: { $0 === dose }) else {
                return
            }
            doses.append(dose)
        }
        state.loanTempBasalStart = dose.startDate
        pendingTempBasalEndStorage = TempBasalEnd(dose: dose, patchEnd: nil, lastRecord: lastRecord)
        log.info(
            "Temp basal of \(dose.startDate) left running at the release no longer runs: ended at \(endedAt), the release, " +
                "until its record - read up to #\(lastRecord) - says where"
        )
        return endedAt
    }

    /// What the records of `dose`, the temp basal of ours left running at the release - the parts kept as it ran, and
    /// `records` - show it delivered: at its rate, of this patch, the first starting on its patch start, each further
    /// one where the one before ended at patch-local midnight. Nil, the reason logged if `logging`, until one ends
    /// elsewhere - where it ended - or where it ran its course.
    internal func loanTempBasalParts(
        of dose: UnfinalizedDose,
        in records: [GetRecordResponse],
        logging: Bool = false
    ) -> (delivered: Double, duration: TimeInterval, sequences: [Int], end: Date)? {
        let snapshot = dose.snapshot
        guard !snapshot.recordMatchDisabled, let pumpStartTime = snapshot.pumpStartTime else {
            if logging {
                log.info("The temp basal of \(dose.startDate) is not taken from its records: its patch start is not known")
            }
            return nil
        }
        let tolerance = RecordSyncer.tempBasalStartTolerance
        let patchId = state.patchId.toUInt64()
        let utcOffset = state.patchUTCOffset ?? TimeInterval(TimeZone.current.secondsFromGMT())
        let ranItsCourse = pumpStartTime.addingTimeInterval(dose.estimatedEndDate.timeIntervalSince(dose.startDate))
        let isComplete = { (end: Date) -> Bool in
            !Self.isPatchMidnight(end, utcOffset: utcOffset) || abs(end.timeIntervalSince(ranItsCourse)) <= tolerance
        }

        var candidates = snapshot.recordedParts
        for response in records.sorted(by: { $0.sequence < $1.sequence })
            where !candidates.contains(where: { $0.sequence == response.sequence })
        {
            guard RecordSyncer.isSamePatch(response.patchId, patchId), case let .basal(record) = response.record,
                  record.type == .ABSOLUTE_TEMP, RecordSyncer.steps(record.rate) == RecordSyncer.steps(dose.value),
                  record.endTime > record.startTime
            else {
                continue
            }
            candidates.append(UnfinalizedDose.RecordedPart(
                sequence: response.sequence,
                patchId: response.patchId & 0xFFFF,
                start: record.startTime,
                end: record.endTime,
                delivered: record.delivered
            ))
        }

        var parts: [UnfinalizedDose.RecordedPart] = []
        for candidate in candidates.sorted(by: { $0.sequence < $1.sequence }) {
            if let last = parts.last, isComplete(last.end) {
                break
            }
            let partStart = parts.last?.end ?? pumpStartTime
            guard RecordSyncer.isSamePatch(candidate.patchId, patchId), abs(candidate.start.timeIntervalSince(partStart)) <= tolerance
            else {
                continue
            }
            parts.append(candidate)
        }

        guard let first = parts.first, let last = parts.last, isComplete(last.end) else {
            if logging {
                log.info("No record read shows where the temp basal of \(dose.startDate) left running at the release ended")
            }
            return nil
        }
        let delivered = parts.reduce(0) { $0 + $1.delivered }
        return (delivered.rounded(toPlaces: 2), last.end.timeIntervalSince(first.start), parts.map(\.sequence), last.end)
    }

    /// Fixes the final of `dose`, the temp basal of ours left running at the release, from `parts` of its records: what
    /// they delivered, ending where they do - on our clock from its start, skew-free, where its first segment is known -
    /// no later than the take. Under `doseReportLock`; the caller hands the final over.
    internal func finalizeLoanEnd(
        _ dose: UnfinalizedDose,
        from parts: (delivered: Double, duration: TimeInterval, sequences: [Int], end: Date)
    ) -> NewPumpEvent? {
        let snapshot = dose.snapshot
        let recorded = snapshot.firstSegmentUncertain ?
            patchTimeOnOurClock(parts.end, notBefore: dose.startDate, notAfter: now()) :
            dose.startDate.addingTimeInterval(parts.duration)
        let end = min(recorded, state.controlTakenAt ?? now())
        log.info(
            "Record(s) \(parts.sequences.map(String.init).joined(separator: ", ")) finalize the temp basal of \(dose.startDate) " +
                "left running at the release: \(String(format: "%.1f", parts.duration / 60)) min on the patch, delivered " +
                "\(parts.delivered) U by its records, ended at \(end)"
        )
        return finalize(dose, deliveredUnits: parts.delivered, endDate: end, .byRecord)
    }
}
