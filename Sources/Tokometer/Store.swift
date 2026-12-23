import AppKit
import CoreServices
import Foundation
import Observation

enum StatsWindow: String, CaseIterable, Identifiable {
    case quarter = "15M", hour = "1H", day = "24H", week = "7D", month = "30D"
    var id: String { rawValue }
    /// Short windows come from individual responses (last 24 h).
    var seconds: Double? {
        switch self {
        case .quarter: return 900
        case .hour: return 3600
        case .day: return 86400
        case .week, .month: return nil
        }
    }
    /// Long windows come from daily history.
    var days: Int? {
        switch self {
        case .week: return 7
        case .month: return 30
        default: return nil
        }
    }
}

struct ModelStats: Identifiable {
    let key: String
    let source: Source
    let model: String
    let tier: String?
    /// The model that was asked for, when a different one answered.
    let requested: String?
    let recent: Double        // median of the last 5 responses
    let median: Double        // median over the window
    let p90: Double
    let count: Int
    let tokens: Int
    let lastSeen: Double
    let points: [Double]      // sparkline: per response, or per day for 7D/30D
    /// Typical speed: median over the last 7 days of history.
    let usual: Double?
    var id: String { key }
    var name: String { displayName(model, tier: tier) }

    /// Recent speed relative to usual, e.g. -0.18 = 18% slower. nil without enough history.
    var change: Double? { usual.map { recent / $0 - 1 } }
}

/// Whether one tool's logs are being picked up.
struct SourceHealth: Identifiable {
    let source: Source
    let logs: LogStatus
    let problem: String?
    var id: Source { source }

    /// Latest history day per source in a single descending pass, exiting early once all sources are found.
    static func latestDays(in history: History) -> [Source: String] {
        var latest: [Source: String] = [:]
        let totalSources = Source.allCases.count
        latest.reserveCapacity(totalSources)
        for day in history.days.keys.sorted(by: >) {
            guard let models = history.days[day] else { continue }
            for key in models.keys {
                if let source = ModelKey.split(key)?.source, latest[source] == nil {
                    latest[source] = day
                    if latest.count == totalSources { return latest }
                }
            }
        }
        return latest
    }

    static func all(
        logs: [Source: LogStatus],
        history: History,
        now: Double,
        latestDays precomputedLatestDays: [Source: String]? = nil
    ) -> [SourceHealth] {
        let latest = precomputedLatestDays ?? latestDays(in: history)
        let yesterday = History.day(now - 86400)
        return Source.allCases.compactMap { source in
            let lastDay = latest[source]
            guard logs[source] != nil || lastDay != nil else { return nil }
            let status = logs[source] ?? LogStatus()
            var problem: String?
            if status.unreadable > 0 {
                problem = "\(status.unreadable) recent log\(status.unreadable == 1 ? "" : "s") can't be read"
            } else if now - status.changed < 86400, now - status.changed > 600, (lastDay ?? "") < yesterday {
                // Most likely the tool changed its log format. Ten minutes leave time for a first reply.
                problem = "logs changed, but no replies found in them"
            }
            return SourceHealth(source: source, logs: status, problem: problem)
        }
    }
}

/// Queue-confined live FSEvents state for `Store`. Only touched on `Store.queue`.
private final class WatchState: @unchecked Sendable {
    var stream: FSEventStreamRef?
    var watchedRoots: [String] = []
    var dirtyPaths = Set<String>()
    var needsFullScan = false
    var lastFullScan: Double = 0
    var cacheDirty = false
    var lastSave: Double = 0
    var scanInFlight = false
}

@MainActor @Observable
final class Store {
    private(set) var samples: [Sample] = [] {
        didSet { dataRevision &+= 1 }
    }
    private(set) var history = History() {
        didSet {
            historyRevision &+= 1
            dataRevision &+= 1
        }
    }
    private(set) var scanning = false
    private(set) var importingHistory = false
    private(set) var logs: [Source: LogStatus] = [:] {
        didSet { logsRevision &+= 1 }
    }
    private(set) var lastFullScan: Date?
    var health: [SourceHealth] {
        // Touch observable properties so SwiftUI tracks dependencies accurately on cache hits.
        let _ = logs.count
        let _ = history.updatedAt
        let minute = clockMinute
        let cacheKey = (historyRevision, logsRevision, minute)
        if let existing = cachedHealthKey, existing == cacheKey {
            return cachedHealth
        }

        let latest = latestDaysBySource()
        let result = SourceHealth.all(logs: logs, history: history, now: nowProvider(), latestDays: latest)
        cachedHealthKey = cacheKey
        cachedHealth = result
        return result
    }
    /// Bumped at most once per minute so rolling windows & 30-min bar expiry stay fresh without 5s churn.
    private(set) var clockMinute: Int = Int(Date().timeIntervalSince1970 / 60)

    var window: StatsWindow = StatsWindow(rawValue: UserDefaults.standard.string(forKey: "window") ?? "") ?? .day {
        didSet { UserDefaults.standard.set(window.rawValue, forKey: "window") }
    }
    /// nil = follow the most recently active model.
    var pinned: String? = UserDefaults.standard.string(forKey: "pinned") {
        didSet { UserDefaults.standard.set(pinned, forKey: "pinned") }
    }
    var showModelInBar: Bool = UserDefaults.standard.object(forKey: "showModelInBar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showModelInBar, forKey: "showModelInBar") }
    }
    /// Tools left out of the panel, the bar and the status. They're still scanned, so history has no gaps.
    var hidden: Set<Source> = Set((UserDefaults.standard.stringArray(forKey: "hidden") ?? []).compactMap(Source.init)) {
        didSet { UserDefaults.standard.set(hidden.map(\.rawValue), forKey: "hidden") }
    }
    /// Providers whose model list is folded away in the panel.
    var collapsed: Set<Source> = Set((UserDefaults.standard.stringArray(forKey: "collapsed") ?? []).compactMap(Source.init)) {
        didSet { if persistCollapsed { UserDefaults.standard.set(collapsed.map(\.rawValue), forKey: "collapsed") } }
    }
    @ObservationIgnored private var persistCollapsed = true

    func toggleCollapsed(_ source: Source) {
        if collapsed.contains(source) { collapsed.remove(source) } else { collapsed.insert(source) }
    }

    @ObservationIgnored nonisolated private let scanner = Scanner()
    @ObservationIgnored nonisolated private let queue = DispatchQueue(label: "tokometer.scan", qos: .utility)
    @ObservationIgnored nonisolated private let watch = WatchState()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?

    deinit {
        timer?.invalidate()
        if let obs = terminateObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let w = watch
        queue.async {
            if let stream = w.stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                w.stream = nil
            }
        }
    }

    // Memoization caches (MainActor-only)
    @ObservationIgnored private var dataRevision: UInt64 = 0
    @ObservationIgnored private var historyRevision: UInt64 = 0
    @ObservationIgnored private var logsRevision: UInt64 = 0
    @ObservationIgnored private var cachedUsualRev: UInt64 = .max
    @ObservationIgnored private var cachedUsualDay: String = ""
    @ObservationIgnored private var cachedUsual: [String: Double] = [:]
    @ObservationIgnored private var cachedStatsKey: (UInt64, StatsWindow, Int)?
    @ObservationIgnored private var cachedStats: [ModelStats] = []
    @ObservationIgnored private var cachedLastDayRev: UInt64 = .max
    @ObservationIgnored private var cachedLastDay: [Source: String] = [:]
    @ObservationIgnored private var cachedHealthKey: (UInt64, UInt64, Int)?
    @ObservationIgnored private var cachedHealth: [SourceHealth] = []
    @ObservationIgnored var nowProvider: () -> Double = { Date().timeIntervalSince1970 }

    nonisolated private static let fullScanInterval: TimeInterval = 120
    nonisolated private static let saveDebounceInterval: TimeInterval = 30

    func start() {
        scanning = true
        queue.async { [weak self] in
            guard let self else { return }
            self.scanner.load()
            let needsImport = self.scanner.needsImport
            if needsImport { self.scanner.prepareImport() }
            let initial = self.scanner.cache.samples, history = self.scanner.history
            DispatchQueue.main.async { self.samples = initial; self.history = history }
            self.startFSEventsIfNeeded()
            self.runScan(forceFull: true, initial: true)
            if needsImport { self.importLogs() }
        }
        let t = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = 1.0
        timer = t

        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.sync {
                self.stopFSEvents()
                if self.watch.cacheDirty {
                    self.scanner.save()
                    self.watch.cacheDirty = false
                }
            }
        }
    }

    func loadCachedForSnapshot(collapsed: Set<Source>) {
        scanner.load()
        _ = scanner.scan()   // in memory only, for what it says about the logs
        logs = scanner.logs
        samples = scanner.cache.samples
        history = scanner.history
        persistCollapsed = false
        self.collapsed = collapsed
    }

    func setStateForTesting(
        logs: [Source: LogStatus]? = nil,
        history: History? = nil,
        clockMinute: Int? = nil
    ) {
        if let logs { self.logs = logs }
        if let history { self.history = history }
        if let clockMinute { self.clockMinute = clockMinute }
    }

    func refresh() {
        queue.async { [weak self] in
            self?.runScan(forceFull: true, initial: false)
        }
    }

    private func tick() {
        let now = Date().timeIntervalSince1970
        let minute = Int(now / 60)
        if minute != clockMinute {
            clockMinute = minute
            let cutoff = now - scanner.lookback
            if samples.contains(where: { $0.end < cutoff }) {
                samples.removeAll { $0.end < cutoff }
            }
        }
        queue.async { [weak self] in
            self?.runScan(forceFull: false, initial: false)
        }
    }

    // MARK: FSEvents (scan queue only)

    nonisolated private func startFSEventsIfNeeded() {
        let roots = scanner.watchedRootPaths()
        guard roots != watch.watchedRoots else { return }
        stopFSEvents()
        watch.watchedRoots = roots
        guard !roots.isEmpty else { return }

        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(watch).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<WatchState>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<WatchState>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, numEvents, eventPaths, eventFlags, _ in
                guard let info else { return }
                let state = Unmanaged<WatchState>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                let rescanMask = FSEventStreamEventFlags(
                    kFSEventStreamEventFlagMustScanSubDirs |
                    kFSEventStreamEventFlagUserDropped |
                    kFSEventStreamEventFlagKernelDropped |
                    kFSEventStreamEventFlagRootChanged |
                    kFSEventStreamEventFlagMount |
                    kFSEventStreamEventFlagUnmount
                )
                for i in 0..<min(numEvents, paths.count) {
                    if (eventFlags[i] & rescanMask) != 0 {
                        state.needsFullScan = true
                    } else {
                        state.dirtyPaths.insert(paths[i])
                    }
                }
            },
            &ctx,
            roots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            flags
        ) else { return }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        watch.stream = stream
    }

    nonisolated private func stopFSEvents() {
        guard let stream = watch.stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        watch.stream = nil
    }

    /// Runs on the scan queue, so it never overlaps a scan.
    nonisolated private func importLogs() {
        DispatchQueue.main.async { self.importingHistory = true }
        scanner.importLogs()
        let history = scanner.history
        DispatchQueue.main.async { self.history = history; self.importingHistory = false }
    }

    nonisolated private func runScan(forceFull: Bool, initial: Bool) {
        guard !watch.scanInFlight else { return }
        watch.scanInFlight = true
        defer { watch.scanInFlight = false }

        let now = Date().timeIntervalSince1970
        let doFull = forceFull
            || watch.stream == nil
            || watch.needsFullScan
            || (now - watch.lastFullScan >= Store.fullScanInterval)

        let dirty: Set<String>?
        if doFull {
            watch.dirtyPaths.removeAll(keepingCapacity: true)
            watch.needsFullScan = false
            watch.lastFullScan = now
            startFSEventsIfNeeded()
            DispatchQueue.main.async { self.scanning = true }
            dirty = nil
        } else {
            if watch.dirtyPaths.isEmpty && !scanner.hasPendingClaude {
                if watch.cacheDirty && (now - watch.lastSave >= Store.saveDebounceInterval) {
                    scanner.save()
                    watch.cacheDirty = false
                    watch.lastSave = now
                }
                return
            }
            dirty = watch.dirtyPaths
            watch.dirtyPaths.removeAll(keepingCapacity: true)
        }

        let new = scanner.scan(dirtyPaths: dirty)
        if !new.isEmpty {
            watch.cacheDirty = true
        }
        if watch.cacheDirty && (initial || now - watch.lastSave >= Store.saveDebounceInterval) {
            scanner.save()
            watch.cacheDirty = false
            watch.lastSave = now
        }

        if doFull {
            let logs = scanner.logs, history = scanner.history
            DispatchQueue.main.async {
                self.scanning = false
                self.lastFullScan = Date(timeIntervalSince1970: now)
                self.logs = logs
                self.history = history   // includes short replies, which don't show up in `new`
            }
        }

        guard !new.isEmpty || initial else { return }
        let history = new.isEmpty ? nil : scanner.history
        DispatchQueue.main.async {
            if !new.isEmpty {
                let cutoff = Date().timeIntervalSince1970 - self.scanner.lookback
                if self.samples.contains(where: { $0.end < cutoff }) {
                    self.samples.removeAll { $0.end < cutoff }
                }
                self.samples.append(contentsOf: new)
                if let history { self.history = history }
            }
        }
    }

    // MARK: Derived

    var stats: [ModelStats] {
        // Touch observable properties so SwiftUI tracks dependencies accurately.
        let _ = samples.count
        let _ = history.updatedAt
        let currentWindow = window
        let minute = clockMinute
        let cacheKey = (dataRevision, currentWindow, minute)
        if let existing = cachedStatsKey, existing == cacheKey {
            return cachedStats
        }

        let result = computeStats(window: currentWindow)
        cachedStatsKey = cacheKey
        cachedStats = result
        return result
    }

    private func computeStats(window: StatsWindow) -> [ModelStats] {
        let usual = usualSpeeds()
        let byKey = Dictionary(grouping: samples, by: \.key).mapValues { $0.sorted { $0.end < $1.end } }

        if let days = window.days {
            let dayKeys = History.lastDays(days)
            var keys = Set<String>()
            for d in dayKeys { keys.formUnion(history.days[d]?.keys ?? [:].keys) }
            return keys.compactMap { key -> ModelStats? in
                // Days with only short replies have no speed to show.
                let perDay = dayKeys.compactMap { history.days[$0]?[key] }.filter { !$0.values.isEmpty }
                let tps = perDay.flatMap(\.values).map(Double.init).sorted()
                guard !tps.isEmpty, let parts = ModelKey.split(key) else { return nil }
                let recent = byKey[key].map { Store.median($0.suffix(5).map(\.tps)) }
                    ?? Store.median(perDay.last?.values.map(Double.init) ?? [])
                return ModelStats(
                    key: key, source: parts.source, model: parts.model, tier: parts.tier,
                    requested: Store.mostCommon(perDay.compactMap(\.requested).reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) }),
                    recent: recent, median: Store.medianOfSorted(tps), p90: Store.p90(tps),
                    count: perDay.reduce(0) { $0 + $1.count },
                    tokens: perDay.reduce(0) { $0 + $1.tokens },
                    lastSeen: byKey[key]?.last?.end ?? lastDayEnd(key, dayKeys),
                    points: perDay.map { Store.median($0.values.map(Double.init)) },
                    usual: usual[key])
            }
            .sorted { $0.lastSeen != $1.lastSeen ? $0.lastSeen > $1.lastSeen : $0.count > $1.count }
        }

        let cutoff = Date().timeIntervalSince1970 - (window.seconds ?? 86400)
        return byKey.compactMap { key, all in
            let sorted = all.filter { $0.end >= cutoff }
            guard let first = sorted.first else { return nil }
            let tps = sorted.map(\.tps).sorted()
            return ModelStats(
                key: key, source: first.source, model: first.model, tier: first.tier,
                requested: Store.mostCommon(sorted.compactMap(\.requested).reduce(into: [:]) { $0[$1, default: 0] += 1 }),
                recent: Store.median(sorted.suffix(5).map(\.tps)),
                median: Store.medianOfSorted(tps), p90: Store.p90(tps),
                count: sorted.count,
                tokens: sorted.reduce(0) { $0 + $1.tokens },
                lastSeen: sorted.last!.end,
                points: sorted.suffix(60).map(\.tps),
                usual: usual[key])
        }
        .sorted { $0.lastSeen > $1.lastSeen }
    }

    /// Median speed per model over the last 7 days of history, once there's enough to trust.
    /// Cached per `(historyRevision, today)` so 5s ticks and UI renders don't recompute it.
    private func usualSpeeds() -> [String: Double] {
        // Always read an observable history property so callers like `barStats` stay subscribed on cache hits.
        let _ = history.updatedAt
        let today = History.day(Date().timeIntervalSince1970)
        if cachedUsualRev == historyRevision, cachedUsualDay == today {
            return cachedUsual
        }
        var values: [String: [Double]] = [:]
        for d in History.lastDays(7) {
            for (key, stat) in history.days[d] ?? [:] { values[key, default: []] += stat.values.map(Double.init) }
        }
        let computed = values.filter { $0.value.count >= 20 }.mapValues { Store.median($0) }
        cachedUsualRev = historyRevision
        cachedUsualDay = today
        cachedUsual = computed
        return computed
    }

    /// Latest history day per source, cached by `historyRevision` so log/clock changes don't rescan history.
    private func latestDaysBySource() -> [Source: String] {
        let _ = history.updatedAt
        if cachedLastDayRev == historyRevision {
            return cachedLastDay
        }
        let computed = SourceHealth.latestDays(in: history)
        cachedLastDayRev = historyRevision
        cachedLastDay = computed
        return computed
    }

    /// For a model only in history: end of the last day it was seen.
    private func lastDayEnd(_ key: String, _ dayKeys: [String]) -> Double {
        guard let i = dayKeys.lastIndex(where: { history.days[$0]?[key] != nil }) else { return 0 }
        return Date().timeIntervalSince1970 - Double(dayKeys.count - 1 - i) * 86400
    }

    typealias BarStats = (name: String, tps: Double, change: Double?)

    /// The model shown in the menu bar: the pinned one, or whichever responded last while that's idle.
    /// nil once nothing has run for a while, so the bar doesn't show a stale speed.
    var barStats: BarStats? {
        let _ = clockMinute
        if let pinned, let stats = barStats(for: pinned) { return stats }
        return samples.lazy.filter { !self.hidden.contains($0.source) }.max { $0.end < $1.end }.flatMap { barStats(for: $0.key) }
    }

    private func barStats(for key: String) -> BarStats? {
        // Find the 5 most recent samples for `key` in a single O(N) pass (no full-array filter+sort).
        var top5: [Sample] = []
        top5.reserveCapacity(6)
        for s in samples where s.key == key {
            if top5.count < 5 {
                top5.append(s)
                if top5.count == 5 { top5.sort { $0.end < $1.end } }
            } else if s.end > top5[0].end {
                top5[0] = s
                top5.sort { $0.end < $1.end }
            }
        }
        if top5.count < 5 { top5.sort { $0.end < $1.end } }
        guard let last = top5.last, Date().timeIntervalSince1970 - last.end < 30 * 60 else { return nil }
        let tps = Store.median(top5.map(\.tps))
        return (displayName(last.model, tier: last.tier), tps, usualSpeeds()[key].map { tps / $0 - 1 })
    }

    static func mostCommon(_ counts: [String: Int]) -> String? {
        counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }

    nonisolated static func p90(_ sorted: [Double]) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
    }

    nonisolated static func medianOfSorted(_ s: [Double]) -> Double {
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    nonisolated static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        return medianOfSorted(v.sorted())
    }
}
