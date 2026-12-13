import Foundation

public struct PendingBolus: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    public let units: Double
    public let sentAt: Date
    public let sequenceAtSend: Int
    public let sequencePatchId: Int?
    public let automatic: Bool
    /// The host's id for the bolus - see `UnfinalizedDose.doseId`. Nil for one saved without it.
    public let doseId: UUID?

    public init(
        units: Double,
        sentAt: Date,
        sequenceAtSend: Int,
        sequencePatchId: Int? = nil,
        automatic: Bool,
        doseId: UUID? = nil
    ) {
        self.units = units
        self.sentAt = sentAt
        self.sequenceAtSend = sequenceAtSend
        self.sequencePatchId = sequencePatchId
        self.automatic = automatic
        self.doseId = doseId
    }

    public init?(rawValue: RawValue) {
        guard let units = rawValue["units"] as? Double, let sentAt = rawValue["sentAt"] as? Date,
              let sequenceAtSend = rawValue["sequenceAtSend"] as? Int, let automatic = rawValue["automatic"] as? Bool
        else {
            return nil
        }
        self.init(
            units: units,
            sentAt: sentAt,
            sequenceAtSend: sequenceAtSend,
            sequencePatchId: rawValue["sequencePatchId"] as? Int,
            automatic: automatic,
            doseId: (rawValue["doseId"] as? String).flatMap(UUID.init(uuidString:))
        )
    }

    public var rawValue: RawValue {
        var raw: RawValue = ["units": units, "sentAt": sentAt, "sequenceAtSend": sequenceAtSend, "automatic": automatic]
        raw["sequencePatchId"] = sequencePatchId
        raw["doseId"] = doseId?.uuidString
        return raw
    }
}

public struct PendingTempBasal: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    public let unitsPerHour: Double
    public let duration: TimeInterval
    public let automatic: Bool
    public let sentAt: Date
    public let sequenceAtSend: Int
    public let priorSegmentStart: Date?
    public let cancelledAt: Date?
    public let cancelSegmentStart: Date?
    /// The host's id for the temp basal - see `UnfinalizedDose.doseId`. Nil for one saved without it.
    public let doseId: UUID?

    public init(
        unitsPerHour: Double,
        duration: TimeInterval,
        automatic: Bool,
        sentAt: Date,
        sequenceAtSend: Int,
        priorSegmentStart: Date?,
        cancelledAt: Date?,
        cancelSegmentStart: Date? = nil,
        doseId: UUID? = nil
    ) {
        self.unitsPerHour = unitsPerHour
        self.duration = duration
        self.automatic = automatic
        self.sentAt = sentAt
        self.sequenceAtSend = sequenceAtSend
        self.priorSegmentStart = priorSegmentStart
        self.cancelledAt = cancelledAt
        self.cancelSegmentStart = cancelSegmentStart
        self.doseId = doseId
    }

    public init?(rawValue: RawValue) {
        guard let unitsPerHour = rawValue["unitsPerHour"] as? Double, let duration = rawValue["duration"] as? TimeInterval,
              let automatic = rawValue["automatic"] as? Bool, let sentAt = rawValue["sentAt"] as? Date,
              let sequenceAtSend = rawValue["sequenceAtSend"] as? Int
        else {
            return nil
        }
        self.init(
            unitsPerHour: unitsPerHour,
            duration: duration,
            automatic: automatic,
            sentAt: sentAt,
            sequenceAtSend: sequenceAtSend,
            priorSegmentStart: rawValue["priorSegmentStart"] as? Date,
            cancelledAt: rawValue["cancelledAt"] as? Date,
            cancelSegmentStart: rawValue["cancelSegmentStart"] as? Date,
            doseId: (rawValue["doseId"] as? String).flatMap(UUID.init(uuidString:))
        )
    }

    public var rawValue: RawValue {
        var raw: RawValue = [
            "unitsPerHour": unitsPerHour,
            "duration": duration,
            "automatic": automatic,
            "sentAt": sentAt,
            "sequenceAtSend": sequenceAtSend
        ]
        raw["priorSegmentStart"] = priorSegmentStart
        raw["cancelledAt"] = cancelledAt
        raw["cancelSegmentStart"] = cancelSegmentStart
        raw["doseId"] = doseId?.uuidString
        return raw
    }
}

public struct HeldBasalDose {
    public let dose: UnfinalizedDose
    public let heldAt: Date

    public init(dose: UnfinalizedDose, heldAt: Date) {
        self.dose = dose
        self.heldAt = heldAt
    }

    init?(rawValue: UnfinalizedDose.RawValue, readAt: Date) {
        guard let dose = UnfinalizedDose(rawValue: rawValue) else {
            return nil
        }
        self.init(dose: dose, heldAt: rawValue["heldAt"] as? Date ?? readAt)
    }

    var rawValue: UnfinalizedDose.RawValue {
        var raw = dose.rawValue
        raw["heldAt"] = heldAt
        return raw
    }
}
