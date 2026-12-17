import Foundation
import CoreFoundation

/// Overnight WHOOP vitals written to Health as Blood Oxygen, Respiratory Rate and Heart Rate Variability.
public enum NightlyVital: String, CaseIterable, Sendable {
    case oxygenSaturation = "spo2"
    case respiratoryRate = "resp-rate"
    /// WHOOP's RMSSD, written to Health's classic HRV type (SDNN), which Bevel's SDNN setting reads.
    case heartRateVariability = "hrv-sdnn"

    /// The private field names are not documented, so a few likely names are accepted.
    public var candidateKeys: [String] {
        switch self {
        case .oxygenSaturation: ["spo2_percentage", "spo2", "spo2_percent", "blood_oxygen", "oxygen_saturation"]
        case .respiratoryRate: ["respiratory_rate", "resp_rate", "respiratory_rate_bpm", "respiration_rate"]
        case .heartRateVariability: ["hrv_rmssd_milli", "hrv_rmssd"]
        }
    }

    /// Percent for oxygen saturation, breaths per minute for respiratory rate, milliseconds for HRV.
    public var plausibleRange: ClosedRange<Double> {
        switch self {
        case .oxygenSaturation: 80...100
        case .respiratoryRate: 5...40
        case .heartRateVariability: 5...300
        }
    }

    /// WHOOP sends SpO2 as a fraction in some payloads and HRV in seconds (`hrv_rmssd`).
    func normalized(_ value: Double) -> Double {
        switch self {
        case .oxygenSaturation where value > 0 && value <= 1: value * 100
        case .heartRateVariability where value > 0 && value < 1: value * 1000
        default: value
        }
    }
}

/// One nightly WHOOP vital, stamped at the middle of the sleep it was measured in. Bevel only counts
/// these readings when they fall inside the sleep; WHOOP's own Health feed stamps them at wake time.
public struct NightlyVitalReading: Equatable, Sendable {
    public var vital: NightlyVital
    public var cycleID: String
    public var value: Double
    /// The sleep the value was measured in; `date` is its midpoint.
    public var sleep: TimeRange
    public var date: Date { sleep.start.addingTimeInterval(sleep.end.timeIntervalSince(sleep.start) / 2) }
    public init(vital: NightlyVital, cycleID: String, value: Double, sleep: TimeRange) {
        self.vital = vital; self.cycleID = cycleID; self.value = value; self.sleep = sleep
    }
    public var syncIdentifier: String { "whoop-\(vital.rawValue):\(cycleID)" }
}

extension NightlyVitalReading {
    /// A night is already covered only when this app wrote it. Other sources' samples never count:
    /// WHOOP's own feed and earlier manual imports sit at wake time (to the second, while the sleep end
    /// carries milliseconds), where Bevel ignores them, so the mid-sleep reading is still written.
    public static func toWrite(_ readings: [NightlyVitalReading], existing: [(start: Date, syncIdentifier: String?)]) -> [NightlyVitalReading] {
        let written = Set(existing.compactMap(\.syncIdentifier))
        return readings.filter { !written.contains($0.syncIdentifier) }
    }
}

/// Reads blood oxygen, respiratory rate and HRV from the private cycles/details payload already used for
/// sleep and recovery. Each value is looked up on the recovery and on the linked sleep (and their `score`
/// objects); values outside a plausible range are dropped rather than written.
public enum WhoopNightlyVitalsAdapter {
    public static func readings(fromCyclesJSON json: Any) -> [NightlyVitalReading] {
        var byID: [String: NightlyVitalReading] = [:]
        for record in records(json) {
            guard let cycle = record["cycle"] as? [String: Any],
                  let recovery = record["recovery"] as? [String: Any],
                  let cycleID = WhoopCycleKey.key(cycle: cycle, recovery: recovery),
                  recovery["state"] as? String == "complete",
                  let sleep = linkedSleep(record: record, recovery: recovery),
                  let range = WhoopPayloadAdapters.timeRange(from: sleep["during"]), range.end > range.start else { continue }
            let sources = [recovery, recovery["score"] as? [String: Any], sleep, sleep["score"] as? [String: Any]].compactMap { $0 }
            for vital in NightlyVital.allCases {
                guard let raw = sources.lazy.flatMap({ source in vital.candidateKeys.lazy.compactMap { number(source[$0]) } }).first
                else { continue }
                let value = vital.normalized(raw)
                guard vital.plausibleRange.contains(value) else { continue }
                let reading = NightlyVitalReading(vital: vital, cycleID: cycleID, value: value, sleep: range)
                byID[reading.syncIdentifier] = reading
            }
        }
        return byID.values.sorted { ($0.date, $0.vital.rawValue) < ($1.date, $1.vital.rawValue) }
    }

    /// Field names (never values) of the recovery and sleep objects, for the sync log when no reading is found.
    public static func fieldNames(fromCyclesJSON json: Any) -> [String] {
        let objects = records(json).flatMap { record -> [[String: Any]] in
            [record["recovery"] as? [String: Any]].compactMap { $0 } + (record["sleeps"] as? [[String: Any]] ?? [])
        }
        let nested = objects.compactMap { $0["score"] as? [String: Any] }.flatMap { $0.keys.map { "score.\($0)" } }
        return Array(Set(objects.flatMap(\.keys) + nested)).sorted()
    }

    /// One line per cycle that produced no nightly reading, saying which check dropped it. Lists only
    /// states, counts, ids and field names (never health values), for the sync log.
    public static func skipReasons(fromCyclesJSON json: Any) -> [String] {
        records(json).compactMap { record -> String? in
            let cycle = record["cycle"] as? [String: Any]
            let cycleID = WhoopCycleKey.key(cycle: cycle, recovery: record["recovery"] as? [String: Any])
                ?? "? (id=\(String(String(describing: cycle?["id"] ?? "nil").prefix(40))), claves ciclo=\((cycle?.keys).map { Array($0).sorted().joined(separator: ",") } ?? "nil"))"
            let started = WhoopPayloadAdapters.timeRange(from: cycle?["during"]).map { WhoopDateCodec.isoString($0.start) }
                ?? (cycle?["during"] as? String) ?? "?"
            let label = "ciclo \(cycleID) (inicio \(started))"
            guard let recovery = record["recovery"] as? [String: Any] else { return "\(label): sin recovery" }
            let state = recovery["state"] as? String ?? "nil"
            guard state == "complete" else { return "\(label): recovery state=\(state)" }
            let sleeps = record["sleeps"] as? [[String: Any]] ?? []
            let sleepList = sleeps.map { sleep in
                "\(sleep["activity_id"] as? String ?? "nil")(nap=\((sleep["is_nap"] as? NSNumber)?.boolValue.description ?? "nil"))"
            }.joined(separator: ", ")
            guard let sleep = linkedSleep(record: record, recovery: recovery) else {
                return "\(label): recovery.activity_id=\(recovery["activity_id"] as? String ?? "nil") no enlaza un unico sueño no-siesta; sueños=[\(sleepList)]"
            }
            guard let range = WhoopPayloadAdapters.timeRange(from: sleep["during"]), range.end > range.start else {
                return "\(label): sueño sin rango during valido (\(String(describing: sleep["during"] ?? "nil")))"
            }
            if !readings(fromCyclesJSON: ["records": [record]]).isEmpty { return nil }
            let keys = [recovery, recovery["score"] as? [String: Any], sleep, sleep["score"] as? [String: Any]]
                .compactMap { $0 }.flatMap(\.keys)
            return "\(label): sin valores plausibles; campos=\(Array(Set(keys)).sorted().joined(separator: ","))"
        }
    }

    private static func records(_ json: Any) -> [[String: Any]] {
        (json as? [String: Any])?["records"] as? [[String: Any]] ?? []
    }
    private static func linkedSleep(record: [String: Any], recovery: [String: Any]) -> [String: Any]? {
        guard let sleepID = recovery["activity_id"] as? String, !sleepID.isEmpty,
              let sleeps = record["sleeps"] as? [[String: Any]] else { return nil }
        let linked = sleeps.filter { $0["activity_id"] as? String == sleepID }
        guard linked.count == 1, (linked[0]["is_nap"] as? NSNumber)?.boolValue != true else { return nil }
        return linked[0]
    }
    private static func number(_ raw: Any?) -> Double? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
}

/// The id a cycle's nightly readings are keyed by (it ends up in each Health sample's sync identifier).
/// WHOOP's private payload used a positive integer; from mid-December 2026 new cycles no longer carry
/// one, so a non-empty string id is accepted as is, and failing that the id of the sleep the recovery
/// is linked to, which is unique per night. Older cycles keep their integer ids, so nights already
/// written keep the same identifier and are not written twice.
public enum WhoopCycleKey {
    public static func key(cycle: [String: Any]?, recovery: [String: Any]?) -> String? {
        if let id = parseID(cycle?["id"]) { return id }
        if let id = parseID(recovery?["cycle_id"]) { return id }
        if let sleepID = recovery?["activity_id"] as? String, !sleepID.isEmpty { return "sleep-" + sleepID }
        return nil
    }
    static func parseID(_ raw: Any?) -> String? {
        if let n = raw as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID(), let id = Int64(n.stringValue), id > 0 else { return nil }
            return String(id)
        }
        if let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        return nil
    }
}
