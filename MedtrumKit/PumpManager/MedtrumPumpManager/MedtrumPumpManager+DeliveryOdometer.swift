import LoopKit

extension MedtrumPumpManager: PumpDeliveryOdometer {
    /// The reservoir's step, as statuses report it
    static let deliveryPulse = 0.05

    /// The patch's starting reservoir less the latest read, in whole pulses, as of that read. A patch whose starting
    /// level was taken after it began delivering - a state saved without it - counts from there.
    public var deliveredUnits: (units: Double, at: Date)? {
        let state = self.state
        guard let initial = state.initialReservoir, let readAt = state.reservoirReadAt else {
            return nil
        }
        let pulses = ((initial - state.reservoir) / Self.deliveryPulse).rounded()
        return (max(0, pulses) * Self.deliveryPulse, readAt)
    }

    public var deliveryPulseUnits: Double {
        Self.deliveryPulse
    }

    /// The loop's sync, past its freshness check. Not without a patch session to read, as the loop's sync skips it.
    public func refreshDeliveredUnits() async -> Bool {
        guard state.patchActivatedAt != nil, !state.pumpState.isSetup, !state.stoppedWithNoSession else {
            return false
        }

        let before = state.reservoirReadAt
        let synced: Date? = await withCheckedContinuation { continuation in
            let resumed = Locked(false)
            syncPumpData { syncedAt in
                var first = false
                resumed.mutate { done in
                    first = !done
                    done = true
                }
                if first {
                    continuation.resume(returning: syncedAt)
                }
            }
        }
        return Self.readReservoirAgain(before: before, after: state.reservoirReadAt, synced: synced)
    }

    /// A sync that completed, with a reservoir read later than `before`
    static func readReservoirAgain(before: Date?, after: Date?, synced: Date?) -> Bool {
        guard synced != nil, let after else {
            return false
        }
        return before.map { after > $0 } ?? true
    }

    /// Our own bolus only: a status tells what a bolus delivered so far, not its amount, so another's end is unknown.
    public var bolusUnderWayEndsAt: Date? {
        guard let bolus = state.bolusDose, !bolus.isFinished else {
            return nil
        }
        return bolus.estimatedEndDate
    }
}
