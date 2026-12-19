import Darwin
import Foundation

/// One model's responses on one local calendar day.
struct DayStat: Codable {
    /// Speeds (t/s) of a uniform random subset of the day's responses, for medians.
    var values: [Float] = []
    /// Responses long enough to measure a speed from, and their output tokens.
    var count = 0
    var tokens = 0
    /// Responses too short to measure. nil, like `hours`, in days written by 1.1 and earlier.
    var short: Int?
    var shortTokens: Int?
    /// Output tokens of all responses by local hour, 24 entries.
    var hours: [Int]?
    /// Models that were asked for, when a different one answered: name -> responses.
    var requested: [String: Int]?

    static let cap = 500

    mutating func add(_ s: Sample, short isShort: Bool = false) {
        if hours == nil { hours = Array(repeating: 0, count: 24) }
        hours![Calendar.current.component(.hour, from: Date(timeIntervalSince1970: s.end))] += s.tokens
        if isShort {
            short = (short ?? 0) + 1
            shortTokens = (shortTokens ?? 0) + s.tokens
            return
        }
        count += 1
        tokens += s.tokens
        if let r = s.requested {
            if requested == nil {
                requested = [r: 1]
            } else {
                requested![r, default: 0] += 1
            }
        }
        if values.count < DayStat.cap {
            values.append(Float(s.tps))
        } else {
            // Reservoir sampling keeps the subset uniform however busy the day gets.
            let j = Int.random(in: 0..<count)
            if j < DayStat.cap { values[j] = Float(s.tps) }
        }
    }
}

/// Daily per-model summaries, kept for good: the tools delete their logs, so old days can't always
/// be rebuilt. Live scanning adds new responses; `Scanner.importLogs` fills in everything before today.
struct History: Codable {
    /// Older days keep fewer speeds, so the file stays small.
    static let fullDays = 30, oldCap = 60
    /// Bumping this wipes history, including days whose logs are gone. To re-read logs, bump `currentImport`.
    /// Bump when model keys change meaning (v2: split by tier and served model, v3: backfill,
    /// v4: count requested models, v5: OpenCode, v6: Grok Build, v7: pi and OMP).
    static let currentVersion = 7
    var version = currentVersion
    /// `currentImport` once every log on disk has been read into `days`. Bump that when a tool is
    /// added or more is recorded per day; reading logs again never loses or double counts anything.
    static let currentImport = 1
    var importVersion: Int?

    /// "yyyy-MM-dd" -> model key -> stats
    var days: [String: [String: DayStat]] = [:]
    /// When samples were last folded in. A fresh scan re-finds the last day's responses;
    /// anything that ended before this was already counted.
    var updatedAt: Double = 0

    mutating func add(_ s: Sample, short: Bool = false) {
        days[History.day(s.end), default: [:]][s.key, default: DayStat()].add(s, short: short)
    }

    /// Takes over days before `today` from a history rebuilt from logs, where the logs show more.
    /// Both only hold responses that really happened, so the fuller one is closer to the truth, and
    /// swapping rather than adding can't count anything twice. Compared per tool, since a
    /// response's model key depends on the tier and names known when it was read.
    mutating func merge(_ logged: History, before today: String) {
        func detail(_ stats: [String: DayStat]) -> (Int, Int, Int) {
            stats.values.reduce((0, 0, 0)) { ($0.0 + $1.count, $0.1 + ($1.short ?? 0), $0.2 + ($1.hours == nil ? 0 : 1)) }
        }
        for (day, stats) in logged.days where day < today {
            for source in Source.allCases {
                let ofSource = { (key: String, _: DayStat) in ModelKey.split(key)?.source == source }
                let new = stats.filter(ofSource), old = (days[day] ?? [:]).filter(ofSource)
                guard detail(new) > detail(old) else { continue }
                for key in old.keys { days[day]![key] = nil }
                days[day, default: [:]].merge(new) { $1 }
            }
        }
    }

    /// Thins the speeds of older days, keeping their spread.
    mutating func compact() {
        let oldest = History.day(Date().timeIntervalSince1970 - Double(History.fullDays) * 86400)
        for (day, stats) in days where day < oldest {
            for (key, stat) in stats where stat.values.count > History.oldCap {
                let sorted = stat.values.sorted()
                days[day]![key]!.values = (0..<History.oldCap).map { sorted[$0 * (sorted.count - 1) / (History.oldCap - 1)] }
            }
        }
    }

    /// Day keys covering the last `n` calendar days including today, oldest first.
    static func lastDays(_ n: Int) -> [String] {
        let now = Date().timeIntervalSince1970
        return (0..<n).reversed().map { day(now - Double($0) * 86400) }
    }

    static func day(_ t: Double) -> String {
        let calendar = Calendar.current
        guard calendar.identifier == .gregorian else {
            // Non-Gregorian calendars name days differently; keep the keys history was written with.
            let c = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: t))
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
        var tt = time_t(t.rounded(.down))
        var lt = tm()
        localtime_r(&tt, &lt)
        let y = Int(lt.tm_year) + 1900
        let m = Int(lt.tm_mon) + 1
        let d = Int(lt.tm_mday)
        let buf: [UInt8] = [
            UInt8(48 + (y / 1000) % 10),
            UInt8(48 + (y / 100) % 10),
            UInt8(48 + (y / 10) % 10),
            UInt8(48 + y % 10),
            45,
            UInt8(48 + (m / 10) % 10),
            UInt8(48 + m % 10),
            45,
            UInt8(48 + (d / 10) % 10),
            UInt8(48 + d % 10),
        ]
        return String(decoding: buf, as: UTF8.self)
    }
}
