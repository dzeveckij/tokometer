import Foundation

/// Per-file incremental parse state, persisted so restarts only read what was appended.
struct FileState: Codable {
    var offset: UInt64 = 0
    var size: UInt64 = 0

    // Codex
    var model: String?
    var lastInput: Double?
    var threadId: String?
    var parentThread: String?
    /// Latest service tier this session logged ("priority" = fast mode).
    var tier: String?

    // Claude Code
    var pending: ClaudePending?
    var recentTs: [String: Double] = [:]   // uuid -> timestamp (bounded)
    var lastNonAssistant: Double?

    // Antigravity (SQLite)
    var stamp: Double?
    var agyLastIdx: Int?
    /// Model names logged in this conversation: enum -> name -> count.
    var agyNames: [Int: [String: Int]]?

    // OpenCode (SQLite): newest message time_updated already read, in ms.
    var openCodeUpdated: Int64?
}

struct ClaudePending: Codable {
    var id: String
    var model: String
    var start: Double
    var last: Double
    var tokens: Int
    var tier: String?
}

struct ScanCache: Codable {
    /// Bump when parsing or filtering changes so stale samples get rebuilt.
    static let currentVersion = 8
    var version = currentVersion
    var files: [String: FileState] = [:]
    var samples: [Sample] = []
    var agyModels: [Int: String] = [:]   // Antigravity model enum -> name
    /// Response id -> end time. Resumed/forked sessions copy old messages into new files.
    var seen: [String: Double] = [:]
    /// The same for responses too short to measure, which only count towards history.
    var seenShort: [String: Double] = [:]
    /// Codex thread id -> latest service tier, so sub-agent sessions can inherit their parent's.
    var threadTiers: [String: String] = [:]
}

/// What the last full scan saw of one tool's logs on disk.
struct LogStatus: Equatable {
    var count = 0
    /// When the newest one changed.
    var changed: Double = 0
    /// Logs from the last day that couldn't be opened or queried.
    var unreadable = 0
}

/// Only touched from Store's serial scan queue.
final class Scanner: @unchecked Sendable {
    /// Settable so tests can point Claude/Codex roots at a temporary directory.
    var home = FileManager.default.homeDirectoryForCurrentUser
    var cache = ScanCache()
    var history = History()
    private var codexDefaultTier: String?
    private var codexConfigMtime: Double?
    private(set) var logs: [Source: LogStatus] = [:]
    /// Databases that couldn't be queried, and since when.
    private var failing: [String: (source: Source, since: Double)] = [:]
    /// How far back `importLogs` has to read; 0 = everything.
    private var importFrom: Double = 0
    /// Too-short responses found by the running scan, by ID.
    private var short: [String: Sample] = [:]
    /// True until the first scan after starting without a usable cache.
    private var freshScan = true
    /// Individual responses kept; log files untouched for longer are skipped entirely.
    let lookback: TimeInterval
    /// True for throwaway one-shot scans (log import, `--dump`) that don't persist `cache.files`/`cache.samples`/`history`.
    let ephemeral: Bool
    /// OpenCode data directory; defaults to $XDG_DATA_HOME/opencode or ~/.local/share/opencode.
    var openCodeDir: URL?
    /// Grok Build home; defaults to $GROK_HOME or ~/.grok.
    var grokHome: URL?
    /// pi / OMP agent dirs; default $PI_CODING_AGENT_DIR or ~/.pi/agent, and ~/.omp/agent.
    var piDir: URL?
    var ompDir: URL?
    /// GitHub Copilot CLI home; defaults to $COPILOT_HOME or ~/.copilot.
    var copilotHome: URL?
    /// Antigravity roots; default ~/.gemini and ~/.t3/userdata/providers/antigravity.
    var antigravityRoots: (gemini: URL, t3: URL)?

    init(lookback: TimeInterval = 86400, ephemeral: Bool = false) {
        self.lookback = lookback
        self.ephemeral = ephemeral
    }

    /// Where cache.json and history.json live; defaults to ~/Library/Application Support/Tokometer.
    var supportDirOverride: URL?
    private var supportDir: URL {
        let dir = supportDirOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tokometer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var cacheURL: URL { supportDir.appendingPathComponent("cache.json") }
    /// Separate from the cache so a cache rebuild never loses history.
    private var historyURL: URL { supportDir.appendingPathComponent("history.json") }

    var hasPendingClaude: Bool {
        cache.files.values.contains { $0.pending != nil }
    }

    /// Root directories to watch with FSEvents for live incremental scanning.
    func watchedRootPaths() -> [String] {
        let gemini = antigravityRoots?.gemini ?? home.appendingPathComponent(".gemini")
        let t3 = antigravityRoots?.t3 ?? home.appendingPathComponent(".t3/userdata/providers/antigravity")
        var candidates: [String] = [
            home.appendingPathComponent(".claude/projects").path,
            home.appendingPathComponent(".codex").path,
            resolvedGrokSessionsDir().path,
            resolvedCopilotSessionsDir().path,
            resolvedOpenCodeDir().path,
            gemini.path,
            t3.path,
        ]
        for (dir, _) in resolvedPiAgentDirs() {
            candidates.append(dir.appendingPathComponent("sessions").path)
        }
        let fm = FileManager.default
        return Array(Set(candidates.filter { fm.fileExists(atPath: $0) })).sorted()
    }

    func load() {
        if let data = try? Data(contentsOf: historyURL) {
            if let h = try? JSONDecoder().decode(History.self, from: data), h.version == History.currentVersion {
                history = h
            } else {
                // Can't be read, but may hold days whose logs are gone: don't let a save overwrite it.
                try? data.write(to: supportDir.appendingPathComponent("history-unreadable.json"), options: .atomic)
            }
        }
        guard let data = try? Data(contentsOf: cacheURL),
              let c = try? JSONDecoder().decode(ScanCache.self, from: data),
              c.version == ScanCache.currentVersion else { return }
        cache = c
        freshScan = false
    }

    /// Whether logs have to be read again for history: a first launch, a new `History.currentImport`,
    /// or so long since the last run that live scanning can't reach back to it.
    var needsImport: Bool {
        history.importVersion != History.currentImport
            || history.updatedAt < Date().timeIntervalSince1970 - lookback
    }

    /// Call before the first live scan. The import replaces whole days before today, so today is left
    /// to live scanning: forget what it counted and let it start over.
    func prepareImport() {
        let now = Date().timeIntervalSince1970
        // Already imported once: only the days since the last run can be missing anything.
        importFrom = history.importVersion == History.currentImport
            ? Calendar.current.startOfDay(for: Date(timeIntervalSince1970: history.updatedAt)).timeIntervalSince1970 : 0
        cache = ScanCache()
        freshScan = true
        history.importVersion = nil   // saved with the first scan, so quitting before the import repeats it
        history.days[History.day(now)] = nil
        history.updatedAt = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: now)).timeIntervalSince1970
    }

    /// Fills in the days before today from the logs on disk.
    func importLogs() {
        guard history.importVersion != History.currentImport else { return }
        // shortcut: reads back 5 years, which also drops broken 1970 dates; raise it in 2028.
        let reach = Date().timeIntervalSince1970 - importFrom + 3600
        let older = Scanner(lookback: min(reach, 5 * 365 * 86400), ephemeral: true)
        older.home = home
        older.openCodeDir = openCodeDir
        older.grokHome = grokHome
        older.piDir = piDir
        older.ompDir = ompDir
        older.copilotHome = copilotHome
        older.antigravityRoots = antigravityRoots
        var logged = History()
        for s in older.scan() { logged.add(s) }
        for s in older.short.values { logged.add(s, short: true) }
        history.merge(logged, before: History.day(Date().timeIntervalSince1970))
        history.importVersion = History.currentImport
        saveHistory()
    }

    func save() {
        let cutoff = Date().timeIntervalSince1970 - lookback
        cache.samples.removeAll { $0.end < cutoff }
        cache.seen = cache.seen.filter { $0.value >= cutoff }
        cache.seenShort = cache.seenShort.filter { $0.value >= cutoff }

        // Keep persisted recentTs compact so cache.json stays small without losing active parent lookups.
        for key in cache.files.keys {
            if let count = cache.files[key]?.recentTs.count, count > 64 {
                Scanner.pruneRecentTs(&cache.files[key]!.recentTs, keep: 64)
            }
        }
        // Evict stale Codex threadTiers no longer referenced by any active session file.
        var activeThreads = Set<String>()
        for st in cache.files.values {
            if let id = st.threadId { activeThreads.insert(id) }
            if let parent = st.parentThread { activeThreads.insert(parent) }
        }
        if cache.threadTiers.count > activeThreads.count {
            cache.threadTiers = cache.threadTiers.filter { activeThreads.contains($0.key) }
        }

        if let data = try? JSONEncoder().encode(cache) { try? data.write(to: cacheURL, options: .atomic) }
        saveHistory()
    }

    private func saveHistory() {
        history.compact()
        if let data = try? JSONEncoder().encode(history) { try? data.write(to: historyURL, options: .atomic) }
    }

    private struct StreamJob {
        let path: String
        let key: String
        let source: Source
        let size: UInt64
        let state: FileState
    }

    private struct StreamResult {
        var state: FileState
        var items: [(Sample, String?)]
        var threadTiers: [(String, String)]
    }

    /// Scans all known log roots (or only `dirtyPaths` when driven by FSEvents), returns newly found samples.
    func scan(dirtyPaths: Set<String>? = nil) -> [Sample] {
        let now = Date().timeIntervalSince1970
        let cutoff = Date(timeIntervalSince1970: now - lookback)
        let cutoffUnix = cutoff.timeIntervalSince1970

        if let dirty = dirtyPaths {
            return scanDirty(dirty, cutoff: cutoff, cutoffUnix: cutoffUnix, now: now)
        }

        var out: [Sample] = []
        codexDefaultTier = readCodexDefaultTier()
        logs = [:]

        var seenKeys: Set<String>? = ephemeral ? nil : Set<String>()
        var streamJobs: [StreamJob] = []
        /// Codex keys by file name: a session found in both sessions/ and archived_sessions/ is read once.
        var claimedKeys = Set<String>()
        var staleKeys: [String] = []

        let codexSessionsRoot = home.appendingPathComponent(".codex/sessions").path
        let codexMinDate = Scanner.codexMinDate(cutoff: cutoff)
        let roots: [(String, Source)] = [
            (home.appendingPathComponent(".claude/projects").path, .claude),
            (codexSessionsRoot, .codex),
            (home.appendingPathComponent(".codex/archived_sessions").path, .codex),
        ]
        for (root, source) in roots {
            let shouldDescend: ((String, String, Int) -> Bool)? = root == codexSessionsRoot ? { path, dirName, depth in
                Scanner.shouldDescendCodexDir(path: path, dirName: dirName, depth: depth, minDate: codexMinDate)
            } : nil
            fastWalkFiles(root: root, shouldDescend: shouldDescend, matchName: { $0.hasSuffix(".jsonl") }) { file in
                // Codex moves sessions into archived_sessions; key by filename so we don't double count.
                let key = source == .codex ? "codex/" + file.name : file.path
                note(source, changed: file.mtime, path: file.path)
                if file.mtime < cutoffUnix {
                    staleKeys.append(key)   // dropped below unless another copy of it is still live
                    return
                }
                guard claimedKeys.insert(key).inserted else { return }
                seenKeys?.insert(key)
                var st: FileState
                if let existing = cache.files[key] {
                    st = existing
                    if existing.size == file.size {
                        if existing.pending != nil {
                            flushIdleClaude(&st, now: now, &out)
                            cache.files[key] = st
                        }
                        return
                    }
                    if file.size < st.offset { st = FileState() } // truncated / rewritten
                } else {
                    st = FileState()
                }
                st.size = file.size
                streamJobs.append(StreamJob(path: file.path, key: key, source: source, size: file.size, state: st))
            }
        }

        for key in staleKeys where !claimedKeys.contains(key) { cache.files[key] = nil }
        processStreamJobs(streamJobs, now: now, &out)

        // Sub-agent responses whose parent's tier wasn't known yet when they were read.
        resolveCodexParentTiers(&out)

        scanAntigravity(cutoff: cutoff, seenKeys: &seenKeys, &out)
        scanOpenCode(cutoff: cutoff, seenKeys: &seenKeys, now: now, &out)
        scanGrok(cutoff: cutoff, seenKeys: &seenKeys, now: now, &out)
        scanPiAgents(cutoff: cutoff, seenKeys: &seenKeys, now: now, &out)
        scanCopilot(cutoff: cutoff, seenKeys: &seenKeys, now: now, &out)

        countFailing(now: now)

        // Evict cache.files entries for files that were deleted from disk.
        if let seen = seenKeys {
            cache.files = cache.files.filter { seen.contains($0.key) }
        }

        finishScan(out, now: now)
        return out
    }

    /// Incremental scan touching ONLY paths flagged by FSEvents plus any idle pending Claude responses.
    private func scanDirty(_ dirty: Set<String>, cutoff: Date, cutoffUnix: Double, now: Double) -> [Sample] {
        var out: [Sample] = []
        if dirty.isEmpty && !hasPendingClaude {
            return out
        }

        struct RootMatcher {
            let canonical: String
            let resolved: String
            init(_ url: URL) {
                let c = url.standardizedFileURL.path + "/"
                let r = url.resolvingSymlinksInPath().standardizedFileURL.path + "/"
                self.canonical = c
                self.resolved = r
            }
            func match(_ path: String) -> String? {
                if path.hasPrefix(canonical) { return path }
                if resolved != canonical, path.hasPrefix(resolved) {
                    return canonical + path.dropFirst(resolved.count)
                }
                return nil
            }
            /// `match`, but nil for paths under a hidden file or directory, which full scans skip too.
            func matchVisible(_ path: String) -> String? {
                guard let p = match(path) else { return nil }
                let rel = p.dropFirst(canonical.count)
                return rel.hasPrefix(".") || rel.contains("/.") ? nil : p
            }
            /// Path components below the root.
            func depth(_ path: String) -> Int {
                path.dropFirst(canonical.count).split(separator: "/").count
            }
        }

        let claudeRoot = RootMatcher(home.appendingPathComponent(".claude/projects"))
        let codexSessionsRoot = RootMatcher(home.appendingPathComponent(".codex/sessions"))
        let codexArchivedRoot = RootMatcher(home.appendingPathComponent(".codex/archived_sessions"))
        let codexConfigURL = home.appendingPathComponent(".codex/config.toml")
        let codexConfigPath = codexConfigURL.standardizedFileURL.path
        let codexConfigResolved = codexConfigURL.resolvingSymlinksInPath().standardizedFileURL.path
        let grokRoot = RootMatcher(resolvedGrokSessionsDir())
        let copilotRoot = RootMatcher(resolvedCopilotSessionsDir())
        let openCodeURL = resolvedOpenCodeDir()
        let openCodeDirPath = openCodeURL.standardizedFileURL.path
        let openCodeRoot = RootMatcher(openCodeURL)
        let openCodeMsgPrefix = openCodeDirPath + "/storage/message/"
        let piRoots = resolvedPiAgentDirs().map { (RootMatcher($0.0.appendingPathComponent("sessions")), $0.1) }
        let geminiRoot = RootMatcher(antigravityRoots?.gemini ?? home.appendingPathComponent(".gemini"))
        let t3Root = RootMatcher(antigravityRoots?.t3 ?? home.appendingPathComponent(".t3/userdata/providers/antigravity"))

        var streamJobs: [StreamJob] = []
        var touchedStreamKeys = Set<String>()
        var goneStreamKeys: [String] = []
        var agyDBs = Set<String>()
        var openCodeDBs = Set<String>()
        var openCodeJSONs = Set<String>()
        var grokFiles = Set<String>()
        var copilotFiles = Set<String>()
        var piEntries: [(String, Source)] = []
        var piSeen = Set<String>()

        if dirty.contains(codexConfigPath) || dirty.contains(codexConfigResolved) {
            codexDefaultTier = readCodexDefaultTier()
        }

        func stripSQLiteSidecar(_ path: String) -> String? {
            if path.hasSuffix(".db") { return path }
            if path.hasSuffix(".db-wal") || path.hasSuffix(".db-shm") { return String(path.dropLast(4)) }
            return nil
        }

        for rawPath in dirty {
            if let path = claudeRoot.matchVisible(rawPath), path.hasSuffix(".jsonl") {
                enqueueStreamPath(path, key: path, source: .claude, cutoffUnix: cutoffUnix, now: now,
                                  &touchedStreamKeys, &goneStreamKeys, &streamJobs, &out)
            } else if let path = codexSessionsRoot.matchVisible(rawPath) ?? codexArchivedRoot.matchVisible(rawPath),
                      path.hasSuffix(".jsonl") {
                let name = (path as NSString).lastPathComponent
                enqueueStreamPath(path, key: "codex/" + name, source: .codex, cutoffUnix: cutoffUnix, now: now,
                                  &touchedStreamKeys, &goneStreamKeys, &streamJobs, &out)
            } else if let path = geminiRoot.match(rawPath), let dbPath = stripSQLiteSidecar(path) {
                // Match only <gemini>/antigravity*/conversations/<file>.db (same rule as antigravityConversationDirs).
                let rel = dbPath.dropFirst(geminiRoot.canonical.count)
                let parts = rel.split(separator: "/")
                if parts.count == 3, parts[0].hasPrefix("antigravity"), parts[1] == "conversations" {
                    agyDBs.insert(dbPath)
                }
            } else if let path = t3Root.match(rawPath), let dbPath = stripSQLiteSidecar(path) {
                // Match <t3>/<id>/<variant>/conversations/<file>.db (same rule as antigravityConversationDirs).
                let rel = dbPath.dropFirst(t3Root.canonical.count)
                let parts = rel.split(separator: "/")
                if parts.count == 4, parts[2] == "conversations" {
                    agyDBs.insert(dbPath)
                }
            } else if let path = openCodeRoot.match(rawPath) {
                if path.hasPrefix(openCodeMsgPrefix), path.hasSuffix(".json"), openCodeRoot.matchVisible(path) != nil {
                    openCodeJSONs.insert(path)
                } else if (path as NSString).deletingLastPathComponent == openCodeDirPath,
                          let dbPath = stripSQLiteSidecar(path),
                          (dbPath as NSString).lastPathComponent.hasPrefix("opencode") {
                    openCodeDBs.insert(dbPath)
                }
            } else if let path = grokRoot.matchVisible(rawPath), path.hasSuffix("/updates.jsonl") {
                grokFiles.insert(path)
            } else if let path = copilotRoot.match(rawPath), path.hasSuffix("/events.jsonl"), copilotRoot.depth(path) == 2 {
                // Only <session-state>/<id>/events.jsonl, the one file per session full scans read.
                copilotFiles.insert(path)
            } else if rawPath.hasSuffix(".jsonl") {
                for (root, src) in piRoots {
                    if let path = root.match(rawPath) {
                        if root.matchVisible(path) != nil, piSeen.insert(path).inserted {
                            piEntries.append((path, src))
                        }
                        break
                    }
                }
            }
        }
        // A Codex session moved to archived_sessions shows up as a missing old path and a new one;
        // forget its state only when no live copy took the key.
        for key in goneStreamKeys where !touchedStreamKeys.contains(key) { cache.files[key] = nil }

        // Flush any idle pending Claude responses on files that weren't modified in this batch.
        for key in cache.files.keys where !touchedStreamKeys.contains(key) {
            if let existing = cache.files[key], existing.pending != nil {
                var st = existing
                flushIdleClaude(&st, now: now, &out)
                cache.files[key] = st
            }
        }

        processStreamJobs(streamJobs, now: now, &out)
        resolveCodexParentTiers(&out)

        if !agyDBs.isEmpty { scanAntigravityPaths(agyDBs, cutoff: cutoff, now: now, &out) }
        if !openCodeDBs.isEmpty || !openCodeJSONs.isEmpty {
            scanOpenCodePaths(dbPaths: openCodeDBs, jsonPaths: openCodeJSONs, cutoff: cutoff, now: now, &out)
        }
        if !grokFiles.isEmpty { scanGrokPaths(grokFiles, cutoff: cutoff, now: now, &out) }
        if !piEntries.isEmpty { scanPiAgentPaths(piEntries, cutoff: cutoff, now: now, &out) }
        if !copilotFiles.isEmpty { scanCopilotPaths(copilotFiles, cutoff: cutoff, now: now, &out) }

        if !out.isEmpty || !short.isEmpty {
            finishScan(out, now: now)
        }
        return out
    }

    private func enqueueStreamPath(
        _ path: String, key: String, source: Source, cutoffUnix: Double, now: Double,
        _ touchedKeys: inout Set<String>, _ goneKeys: inout [String], _ jobs: inout [StreamJob], _ out: inout [Sample]
    ) {
        guard !touchedKeys.contains(key) else { return }
        guard let info = fastStat(path), info.mtime >= cutoffUnix else {
            goneKeys.append(key)
            return
        }
        touchedKeys.insert(key)
        var st: FileState
        if let existing = cache.files[key] {
            st = existing
            if existing.size == info.size {
                if existing.pending != nil {
                    flushIdleClaude(&st, now: now, &out)
                    cache.files[key] = st
                }
                return
            }
            if info.size < st.offset { st = FileState() }
        } else {
            st = FileState()
        }
        st.size = info.size
        jobs.append(StreamJob(path: path, key: key, source: source, size: info.size, state: st))
    }

    private func processStreamJobs(_ jobs: [StreamJob], now: Double, _ out: inout [Sample]) {
        guard !jobs.isEmpty else { return }
        let defaultTier = codexDefaultTier
        // Schedule largest unread byte ranges first (LPT) to avoid multi-core tail stragglers.
        let order = jobs.indices.sorted {
            let a = jobs[$0].size >= jobs[$0].state.offset ? jobs[$0].size - jobs[$0].state.offset : 0
            let b = jobs[$1].size >= jobs[$1].state.offset ? jobs[$1].size - jobs[$1].state.offset : 0
            return a > b
        }
        var results = [StreamResult?](repeating: nil, count: jobs.count)

        results.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            parallelForWithBuffer(count: order.count) { slot, buffer in
                let i = order[slot]
                let job = jobs[i]
                var st = job.state
                var items: [(Sample, String?)] = []
                var threadTiers: [(String, String)] = []

                switch job.source {
                case .claude:
                    st.offset = forEachLine(path: job.path, from: st.offset, buffer: buffer) { line in
                        Scanner.handleClaudeLine(line, &st, &items)
                    }
                    Scanner.flushIdleClaudeStatic(&st, now: now, &items)
                    if st.recentTs.count > 64 {
                        Scanner.pruneRecentTs(&st.recentTs, keep: 64)
                    }
                    if ephemeral { st.recentTs.removeAll(keepingCapacity: false) }
                case .codex:
                    st.offset = forEachLine(path: job.path, from: st.offset, buffer: buffer) { line in
                        Scanner.handleCodexLine(line, defaultTier: defaultTier, &st, &items, &threadTiers)
                    }
                case .copilot, .antigravity, .opencode, .grok, .pi, .omp:
                    break
                }
                ptr[i] = StreamResult(state: st, items: items, threadTiers: threadTiers)
            }
        }

        // Merge in original deterministic order for identical dedup and state semantics.
        for i in jobs.indices {
            guard let res = results[i] else { continue }
            if !ephemeral {
                cache.files[jobs[i].key] = res.state
            }
            for (tid, tier) in res.threadTiers {
                cache.threadTiers[tid] = tier
            }
            for (sample, id) in res.items {
                add(sample, id: id, now: now, &out)
            }
        }
    }

    private func resolveCodexParentTiers(_ out: inout [Sample]) {
        func resolve(_ s: inout Sample) {
            guard let tier = s.tier, tier.hasPrefix(Scanner.parentMarker) else { return }
            let parent = String(tier.dropFirst(Scanner.parentMarker.count))
            s.tier = Scanner.normalizeTier(cache.threadTiers[parent] ?? codexDefaultTier)
        }
        for i in out.indices { resolve(&out[i]) }
        for id in short.keys { resolve(&short[id]!) }
    }

    private func finishScan(_ out: [Sample], now: Double) {
        guard !ephemeral else { return }
        if !out.isEmpty {
            cache.samples.append(contentsOf: out)
            for s in out where !freshScan || s.end > history.updatedAt { history.add(s) }
        }
        for s in short.values where !freshScan || s.end > history.updatedAt { history.add(s, short: true) }
        short = [:]
        history.updatedAt = now
        freshScan = false
    }

    // MARK: Codex

    private static func handleCodexLine(
        _ line: UnsafeRawBufferPointer,
        defaultTier: String?,
        _ st: inout FileState,
        _ items: inout [(Sample, String?)],
        _ threadTiers: inout [(String, String)]
    ) {
        let head = UnsafeRawBufferPointer(rebasing: line.prefix(320))
        guard let top = bytesValue(after: "\"type\":\"", in: head) else { return }

        if bytesEqual(top, "turn_context") {
            guard let obj = decodeJSON(line), let p = obj["payload"] as? [String: Any] else { return }
            if let m = p["model"] as? String { st.model = m }
        } else if bytesEqual(top, "session_meta") {
            guard let obj = decodeJSON(line), let p = obj["payload"] as? [String: Any] else { return }
            st.threadId = p["id"] as? String
            st.parentThread = p["parent_thread_id"] as? String
        } else if bytesEqual(top, "token_usage_record") {
            guard let ts = rawTimestamp(head), let obj = decodeJSON(line), let p = obj["payload"] as? [String: Any],
                  let usage = p["usage"] as? [String: Any], let tokens = usage["output_tokens"] as? Int else { return }
            if let start = st.lastInput, let model = st.model {
                items.append((
                    Sample(source: .codex, model: model, end: ts, duration: ts - start, tokens: tokens,
                           tier: codexTierStatic(st, defaultTier: defaultTier)),
                    p["response_id"] as? String
                ))
            }
            st.lastInput = ts
        } else if bytesEqual(top, "event_msg") {
            guard let pt = bytesValue(after: "\"payload\":{\"type\":\"", in: head) else { return }
            if bytesEqual(pt, "task_started") {
                if let ts = rawTimestamp(head) { st.lastInput = ts }
            } else if bytesEqual(pt, "thread_settings_applied") {
                guard let obj = decodeJSON(line), let p = obj["payload"] as? [String: Any],
                      let settings = p["thread_settings"] as? [String: Any] else { return }
                let tier = settings["service_tier"] as? String ?? "default"
                st.tier = tier
                if let id = st.threadId { threadTiers.append((id, tier)) }
            }
        } else if bytesEqual(top, "response_item") {
            guard let pt = bytesValue(after: "\"payload\":{\"type\":\"", in: head) else { return }
            if bytesHasSuffix(pt, "_output") || (bytesEqual(pt, "message") && bytesContains(head, "\"role\":\"user\"")) {
                if let ts = rawTimestamp(head) { st.lastInput = ts }
            }
        }
    }

    @inline(__always)
    private static func bytesHasSuffix(_ slice: UnsafeRawBufferPointer, _ suffix: StaticString) -> Bool {
        let n = suffix.utf8CodeUnitCount
        guard slice.count >= n, let base = slice.baseAddress else { return false }
        return memcmp(base + (slice.count - n), suffix.utf8Start, n) == 0
    }

    @inline(__always)
    private static func rawTimestamp(_ head: UnsafeRawBufferPointer) -> Double? {
        guard let v = bytesValue(after: "\"timestamp\":\"", in: head), let base = v.baseAddress else { return nil }
        return parseISO(base.assumingMemoryBound(to: UInt8.self), count: v.count)
    }

    /// Codex sessions log their tier only when settings are applied. Sub-agents usually
    /// don't, and inherit the parent's; anything else falls back to config.toml.
    private static func codexTierStatic(_ st: FileState, defaultTier: String?) -> String? {
        if let tier = st.tier { return Scanner.normalizeTier(tier) }
        if let parent = st.parentThread {
            return Scanner.parentMarker + parent   // resolved after this scan's files are merged
        }
        return Scanner.normalizeTier(defaultTier)
    }

    private static let parentMarker = "parent:"

    /// "priority" is Codex's fast mode; standard tiers get no label.
    static func normalizeTier(_ tier: String?) -> String? {
        switch tier {
        case nil, "default", "standard", "auto": return nil
        case "priority", "fast": return "fast"
        case let other?: return other
        }
    }

    private func readCodexDefaultTier() -> String? {
        let path = home.appendingPathComponent(".codex/config.toml").path
        guard let mtime = fastMtime(path) else {
            codexConfigMtime = nil
            return nil
        }
        if codexConfigMtime == mtime { return codexDefaultTier }
        codexConfigMtime = mtime
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("service_tier") {
            return line.split(separator: "\"").dropFirst().first.map(String.init)
        }
        return nil
    }

    // MARK: Claude Code

    private enum ClaudeLineType { case other, user, assistant }

    /// Zero-allocation byte-level Claude JSONL parser. Skips giant `"content"`/`"toolUseResult"`/blob
    /// payloads at NEON `memchr` speed, falling back to `JSONSerialization` if any key/string is escaped.
    private static func handleClaudeLine(
        _ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [(Sample, String?)]
    ) {
        var ts: Double?
        var lineType = ClaudeLineType.other
        var sawType = false
        var uuidSlice: UnsafeRawBufferPointer?
        var parentUuidSlice: UnsafeRawBufferPointer?
        var sawParentUuid = false
        var messageSlice: UnsafeRawBufferPointer?
        var needsFallback = false

        let ok = scanJSONObjectUntil(line) { key, val in
            switch key.count {
            case 4:
                if bytesEqual(key, "type") {
                    sawType = true
                    if let s = unescapedJSONString(val, needsFallback: &needsFallback) {
                        if bytesEqual(s, "assistant") { lineType = .assistant }
                        else if bytesEqual(s, "user") { lineType = .user }
                        else { lineType = .other }
                    }
                } else if bytesEqual(key, "uuid") {
                    uuidSlice = unescapedJSONString(val, needsFallback: &needsFallback)
                }
            case 7:
                if bytesEqual(key, "message") {
                    messageSlice = val
                }
            case 9:
                if bytesEqual(key, "timestamp") {
                    if let s = unescapedJSONString(val, needsFallback: &needsFallback), let base = s.baseAddress {
                        ts = parseISO(base.assumingMemoryBound(to: UInt8.self), count: s.count)
                    }
                }
            case 10:
                if bytesEqual(key, "parentUuid") {
                    sawParentUuid = true
                    parentUuidSlice = unescapedJSONString(val, needsFallback: &needsFallback)
                }
            default:
                break
            }
            if needsFallback { return false }
            // Early exit once all needed top-level fields are found (skips multi-MB trailing toolUseResult blobs).
            if ts != nil, sawType, sawParentUuid, uuidSlice != nil {
                if lineType == .user { return false }
                if lineType == .assistant, messageSlice != nil { return false }
            }
            return true
        }

        if !ok || needsFallback {
            handleClaudeFallback(line, &st, &items)
            return
        }
        guard let ts else { return }

        if lineType == .assistant, let msgRaw = messageSlice {
            var idSlice: UnsafeRawBufferPointer?
            var modelSlice: UnsafeRawBufferPointer?
            var usageSlice: UnsafeRawBufferPointer?
            var msgFallback = false

            let msgOK = scanJSONObjectUntil(msgRaw) { key, val in
                switch key.count {
                case 2:
                    if bytesEqual(key, "id") {
                        idSlice = unescapedJSONString(val, needsFallback: &msgFallback)
                    }
                case 5:
                    if bytesEqual(key, "model") {
                        modelSlice = unescapedJSONString(val, needsFallback: &msgFallback)
                    } else if bytesEqual(key, "usage") {
                        usageSlice = val
                    }
                default:
                    break
                }
                if msgFallback { return false }
                return !(idSlice != nil && modelSlice != nil && usageSlice != nil)
            }
            if !msgOK || msgFallback {
                handleClaudeFallback(line, &st, &items)
                return
            }

            if let idSlice, let modelSlice, !bytesEqual(modelSlice, "<synthetic>"),
               let usageRaw = usageSlice, usageRaw.first == 0x7B {
                var tokens = 0
                var speedSlice: UnsafeRawBufferPointer?
                var usageFallback = false

                let usageOK = scanJSONObject(usageRaw) { key, val in
                    if key.count == 13, bytesEqual(key, "output_tokens") {
                        if let n = parseJSONInt(val) {
                            tokens = n
                        } else if !bytesEqual(val, "null") {
                            usageFallback = true
                        }
                    } else if key.count == 5, bytesEqual(key, "speed") {
                        speedSlice = unescapedJSONString(val, needsFallback: &usageFallback)
                    }
                }
                if !usageOK || usageFallback {
                    handleClaudeFallback(line, &st, &items)
                    return
                }

                let id = stringFromBytes(idSlice)
                let model = stringFromBytes(modelSlice)
                let tier = Scanner.normalizeTier(speedSlice.map(stringFromBytes))
                if var p = st.pending, p.id == id {
                    p.last = max(p.last, ts)
                    p.tokens = max(p.tokens, tokens)
                    st.pending = p
                } else {
                    if let p = st.pending { emitStatic(p, &items) }
                    let parentTs = parentUuidSlice.flatMap { st.recentTs[stringFromBytes($0)] }
                    let start = parentTs ?? st.lastNonAssistant ?? ts
                    st.pending = ClaudePending(id: id, model: model, start: start, last: ts, tokens: tokens, tier: tier)
                }
            }
        } else if lineType == .user {
            // Not the end of the pending response: tools can run (and post results) while
            // the same message is still streaming. It ends when the next message starts.
            st.lastNonAssistant = ts
        }

        if let uuidSlice {
            if st.recentTs.count > 2000 { Scanner.pruneRecentTs(&st.recentTs, keep: 256) }
            let uuid = stringFromBytes(uuidSlice)
            // Only prompts/tool results and responses mark real time. Attachments and other
            // bookkeeping entries are often written when the response lands, so they inherit
            // their parent's time instead of cutting the measured duration short.
            if lineType == .user || lineType == .assistant {
                st.recentTs[uuid] = ts
            } else {
                let parentTs = parentUuidSlice.flatMap { st.recentTs[stringFromBytes($0)] }
                st.recentTs[uuid] = parentTs ?? ts
            }
        }
    }

    private static func handleClaudeFallback(
        _ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [(Sample, String?)]
    ) {
        guard let obj = decodeJSON(line), let tsStr = obj["timestamp"] as? String, let ts = parseISO(tsStr) else { return }
        let type = obj["type"] as? String
        if type == "assistant", let msg = obj["message"] as? [String: Any],
           let id = msg["id"] as? String, let model = msg["model"] as? String, model != "<synthetic>",
           let usage = msg["usage"] as? [String: Any] {
            let tokens = usage["output_tokens"] as? Int ?? 0
            let tier = Scanner.normalizeTier(usage["speed"] as? String)
            if var p = st.pending, p.id == id {
                p.last = max(p.last, ts); p.tokens = max(p.tokens, tokens); st.pending = p
            } else {
                if let p = st.pending { emitStatic(p, &items) }
                let parentTs = (obj["parentUuid"] as? String).flatMap { st.recentTs[$0] }
                let start = parentTs ?? st.lastNonAssistant ?? ts
                st.pending = ClaudePending(id: id, model: model, start: start, last: ts, tokens: tokens, tier: tier)
            }
        } else if type == "user" {
            st.lastNonAssistant = ts
        }
        if let uuid = obj["uuid"] as? String {
            if st.recentTs.count > 2000 { Scanner.pruneRecentTs(&st.recentTs, keep: 256) }
            let parentTs = (obj["parentUuid"] as? String).flatMap { st.recentTs[$0] }
            st.recentTs[uuid] = (type == "user" || type == "assistant") ? ts : (parentTs ?? ts)
        }
    }

    /// Keeps the `keep` newest UUID timestamps instead of wiping all entries on overflow.
    static func pruneRecentTs(_ map: inout [String: Double], keep: Int) {
        guard map.count > keep else { return }
        let newest = map.sorted { $0.value > $1.value }.prefix(keep)
        var compacted = Dictionary<String, Double>(minimumCapacity: keep)
        for (k, v) in newest { compacted[k] = v }
        map = compacted
    }

    /// A Claude response that nothing followed yet: count it once it's clearly finished.
    private func flushIdleClaude(_ st: inout FileState, now: Double, _ out: inout [Sample]) {
        guard let p = st.pending, now - p.last > 30 else { return }
        add(Sample(source: .claude, model: p.model, end: p.last, duration: p.last - p.start, tokens: p.tokens,
                   tier: p.tier),
            id: p.id, now: now, &out)
        st.pending = nil
    }

    private static func flushIdleClaudeStatic(_ st: inout FileState, now: Double, _ items: inout [(Sample, String?)]) {
        guard let p = st.pending, now - p.last > 30 else { return }
        emitStatic(p, &items)
        st.pending = nil
    }

    private static func emitStatic(_ p: ClaudePending, _ items: inout [(Sample, String?)]) {
        items.append((
            Sample(source: .claude, model: p.model, end: p.last, duration: p.last - p.start, tokens: p.tokens,
                   tier: p.tier),
            p.id
        ))
    }

    func add(_ s: Sample, id: String? = nil, now: Double? = nil, _ out: inout [Sample]) {
        let current = now ?? Date().timeIntervalSince1970
        // Below ~200 output tokens the wait for the first token dominates and the
        // measured rate says more about latency than speed, so skip those.
        guard s.tokens > 0, s.end >= current - lookback else { return }
        guard s.tokens >= 200, s.duration > 0.2, s.tps < 5000 else {
            let id = id ?? "\(s.key)|\(s.end)|\(s.tokens)"
            guard cache.seen[id] == nil, cache.seenShort[id] == nil else { return }
            cache.seenShort[id] = s.end
            short[id] = s
            return
        }
        if let id {
            guard cache.seen[id] == nil else { return }
            cache.seen[id] = s.end
            short[id] = nil   // a copy in a forked session had no usable duration
        }
        out.append(s)
    }

    // MARK: Helpers

    /// Conservative day buffer subtracted from `cutoff` when pruning `.codex/sessions/YYYY/MM/DD` directories,
    /// accounting for timezone differences and long-running/resumed multi-day sessions.
    static let codexDateBufferDays = 7

    /// Computes the minimum UTC `(year, month, day)` retained when walking `.codex/sessions`.
    static func codexMinDate(cutoff: Date, bufferDays: Int = codexDateBufferDays) -> (year: Int, month: Int, day: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let minDate = cutoff.addingTimeInterval(-Double(bufferDays) * 86400)
        let comps = cal.dateComponents([.year, .month, .day], from: minDate)
        return (comps.year ?? 0, comps.month ?? 1, comps.day ?? 1)
    }

    /// Prunes `.codex/sessions` `YYYY`, `YYYY/MM`, and `YYYY/MM/DD` directories strictly older than `minDate`.
    /// Returns `true` for any non-numeric, malformed, or unexpected directory layout so custom dirs are never dropped.
    static func shouldDescendCodexDir(
        path: String,
        dirName: String,
        depth: Int,
        minDate: (year: Int, month: Int, day: Int)
    ) -> Bool {
        switch depth {
        case 0:
            guard let year = parseExactDigits(dirName[...], length: 4) else { return true }
            return year >= minDate.year
        case 1:
            guard let comps = trailingPathComponents(path, count: 2),
                  let year = parseExactDigits(comps[0], length: 4),
                  let month = parseExactDigits(comps[1], length: 2),
                  (1...12).contains(month) else { return true }
            return (year, month) >= (minDate.year, minDate.month)
        case 2:
            guard let comps = trailingPathComponents(path, count: 3),
                  let year = parseExactDigits(comps[0], length: 4),
                  let month = parseExactDigits(comps[1], length: 2),
                  let day = parseExactDigits(comps[2], length: 2),
                  (1...12).contains(month), (1...31).contains(day) else { return true }
            return (year, month, day) >= (minDate.year, minDate.month, minDate.day)
        default:
            return true
        }
    }

    private static func parseExactDigits(_ s: Substring, length: Int) -> Int? {
        let utf8 = s.utf8
        guard utf8.count == length else { return nil }
        var value = 0
        for byte in utf8 {
            guard byte >= 48, byte <= 57 else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        return value
    }

    private static func trailingPathComponents(_ path: String, count: Int) -> [Substring]? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= count else { return nil }
        return Array(parts.suffix(count))
    }

    /// Records a log found by a full scan. Databases leave out `path` and use `noteQuery`.
    func note(_ source: Source, changed: Double, path: String? = nil) {
        logs[source, default: LogStatus()].count += 1
        logs[source]!.changed = max(logs[source]!.changed, changed)
        if let path, changed >= Date().timeIntervalSince1970 - lookback, access(path, R_OK) != 0 { logs[source]!.unreadable += 1 }
    }

    /// Databases are often locked for a while as their tool writes; they're retried, so that's no problem yet.
    func noteQuery(_ source: Source, path: String, ok: Bool) {
        failing[path] = ok ? nil : failing[path] ?? (source, Date().timeIntervalSince1970)
    }

    func countFailing(now: Double) {
        failing = failing.filter { access($0.key, F_OK) == 0 }
        for f in failing.values where now - f.since > 600 { logs[f.source, default: LogStatus()].unreadable += 1 }
    }

    static func decodeJSON(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let base = line.baseAddress else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func json(_ line: UnsafeRawBufferPointer) -> [String: Any]? {
        Scanner.decodeJSON(line)
    }
}
