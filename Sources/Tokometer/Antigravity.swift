import Darwin
import Foundation
import SQLite3

/// Antigravity (app, CLI, IDE, Insiders) keeps each conversation in a SQLite DB under
/// ~/.gemini/<variant>/conversations (T3 Code: ~/.t3/userdata/providers/antigravity/<id>/<variant>/conversations).
/// Model responses are `steps` rows with step_type 15; their `metadata` protobuf holds:
///   .1 created timestamp, .7 completed timestamp,
///   .9 usage { .1 requested model enum, .3 output tokens, .11 response id },
///   .20 { .3 generation index = gen_metadata idx }, .24 { .8 requested model name }.
/// `gen_metadata` rows, one per generation, hold
///   .1 { .4 { .11 response id }, .19 backend model that actually ran }
///   .3 { .1 model enum, .28 requested model name }.
/// Some fields are optional: T3 Code's Antigravity logs no enum, response id or .3 config, so
/// responses are matched to their generation by index and the requested name comes from .24.
/// The requested model is often served by a different backend (e.g. "gemini-3.8-flash-high"
/// by "gemini-3.8-flash" or "gemini-3.8-flash-n", which differ in speed), so samples use the
/// backend model and keep the requested one alongside.
extension Scanner {
    struct RawAgyStep {
        let start: Double
        let end: Double
        let tokens: Int
        let modelEnum: Int
        let explicitRequested: String?
        let responseId: String?
        let generation: Int64?
    }

    private struct AgyDBJob {
        let path: String
        let stamp: Double
        let size: UInt64
        let state: FileState
    }

    private struct AgyDBResult {
        let path: String
        let stamp: Double
        var state: FileState
        let steps: [RawAgyStep]
        let served: [String: String]
        let servedAt: [Int64: String]
        let replacedNames: Bool
        let addedNames: [(Int, String)]
        let genRowsRead: Int
        let ok: Bool
    }

    func scanAntigravity(cutoff: Date, dirs: [URL]? = nil, seenKeys: inout Set<String>?, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [AgyDBJob] = []

        for dir in dirs ?? antigravityConversationDirs() {
            let dirPath = dir.path
            guard let dp = opendir(dirPath) else { continue }
            defer { closedir(dp) }

            var dbNames: [String] = []
            var walNames = Set<String>()
            while let ent = readdir(dp) {
                let namePtr = withUnsafePointer(to: &ent.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { $0 }
                }
                if namePtr[0] == 0x2E { continue }
                let name = String(cString: namePtr)
                if name.hasSuffix(".db") {
                    dbNames.append(name)
                } else if name.hasSuffix(".db-wal") {
                    walNames.insert(name)
                }
            }

            for name in dbNames {
                let path = dirPath + "/" + name
                let dbStat = fastStat(path)
                var stamp = dbStat?.mtime ?? 0
                var size = dbStat?.size ?? 0
                let walName = name + "-wal"
                if walNames.contains(walName), let ws = fastStat(dirPath + "/" + walName) {
                    if ws.mtime > stamp { stamp = ws.mtime }
                    size &+= ws.size
                }
                note(.antigravity, changed: stamp)
                if stamp < cutoffUnix {
                    cache.files[path] = nil
                    continue
                }
                seenKeys?.insert(path)
                let st = cache.files[path] ?? FileState()
                if st.stamp == stamp { continue }
                jobs.append(AgyDBJob(path: path, stamp: stamp, size: size, state: st))
            }
        }

        processAntigravityJobs(jobs, now: Date().timeIntervalSince1970, &out)
    }

    func scanAntigravity(cutoff: Date, dirs: [URL]? = nil, _ out: inout [Sample]) {
        var ignored: Set<String>? = nil
        scanAntigravity(cutoff: cutoff, dirs: dirs, seenKeys: &ignored, &out)
    }

    func scanAntigravityPaths(_ paths: Set<String>, cutoff: Date, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [AgyDBJob] = []
        for path in paths.sorted() {
            let dbStat = fastStat(path)
            var stamp = dbStat?.mtime ?? 0
            var size = dbStat?.size ?? 0
            if let ws = fastStat(path + "-wal") {
                if ws.mtime > stamp { stamp = ws.mtime }
                size &+= ws.size
            }
            if stamp == 0 || stamp < cutoffUnix {
                cache.files[path] = nil
                continue
            }
            let st = cache.files[path] ?? FileState()
            if st.stamp == stamp { continue }
            jobs.append(AgyDBJob(path: path, stamp: stamp, size: size, state: st))
        }
        processAntigravityJobs(jobs, now: now, &out)
    }

    private func processAntigravityJobs(_ jobs: [AgyDBJob], now: Double, _ out: inout [Sample]) {
        guard !jobs.isEmpty else { return }

        let order = jobs.indices.sorted { jobs[$0].size > jobs[$1].size }
        var results = [AgyDBResult?](repeating: nil, count: jobs.count)
        results.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            parallelFor(count: order.count) { slot in
                let i = order[slot]
                let job = jobs[i]
                var st = job.state
                let (steps, served, servedAt, replacedNames, addedNames, genRowsRead, ok) = Scanner.readAntigravityDB(path: job.path, &st)
                if ok { st.stamp = job.stamp }
                ptr[i] = AgyDBResult(
                    path: job.path, stamp: job.stamp, state: st,
                    steps: steps, served: served, servedAt: servedAt,
                    replacedNames: replacedNames, addedNames: addedNames,
                    genRowsRead: genRowsRead, ok: ok
                )
            }
        }

        var anyNamesUpdated = false
        for r in results {
            guard let r else { continue }
            cache.files[r.path] = r.state
            noteQuery(.antigravity, path: r.path, ok: r.ok)
            agyGenMetadataRowsRead += r.genRowsRead
            if r.replacedNames || r.addedNames.contains(where: { cache.agyModels[$0.0] != $0.1 }) {
                anyNamesUpdated = true
            }
        }
        if anyNamesUpdated { refreshAgyModelNames() }

        for r in results {
            guard let r, !r.steps.isEmpty else { continue }
            for step in r.steps {
                let requested = step.explicitRequested ?? cache.agyModels[step.modelEnum]
                let actual = step.responseId.flatMap { r.served[$0] } ?? step.generation.flatMap { r.servedAt[$0] }
                add(Sample(source: .antigravity,
                           model: actual ?? requested ?? "model-\(step.modelEnum)",
                           end: step.end,
                           duration: step.end - step.start,
                           tokens: step.tokens,
                           requested: actual != nil && actual != requested ? requested : nil),
                    now: now, &out)
            }
        }
    }

    /// Every `conversations` dir Antigravity writes to:
    ///   ~/.gemini/antigravity*/conversations (app, -cli, -ide, -insiders, …), and
    ///   ~/.t3/userdata/providers/antigravity/<id>/<variant>/conversations, where T3 Code runs it
    ///   with its own data dir.
    func antigravityConversationDirs() -> [URL] {
        let fm = FileManager.default
        func subdirs(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted().map { url.appendingPathComponent($0) }
        }
        let gemini = antigravityRoots?.gemini ?? home.appendingPathComponent(".gemini")
        let t3 = antigravityRoots?.t3 ?? home.appendingPathComponent(".t3/userdata/providers/antigravity")
        let variants = subdirs(gemini).filter { $0.lastPathComponent.hasPrefix("antigravity") }
            + subdirs(t3).flatMap(subdirs)
        return variants.map { $0.appendingPathComponent("conversations") }
            .filter { var isDir: ObjCBool = false; return fm.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue }
    }

    /// Thread-safe SQLite + zero-alloc protobuf reader for a single Antigravity conversation DB.
    /// Queries `steps` first so WAL touches without new completed step_type=15 rows skip `gen_metadata` entirely.
    private static func readAntigravityDB(
        path: String, _ st: inout FileState
    ) -> (steps: [RawAgyStep], served: [String: String], servedAt: [Int64: String], replacedNames: Bool, addedNames: [(Int, String)], genRowsRead: Int, ok: Bool) {
        var db: OpaquePointer?
        guard sqlite3_open_v2("file:\(path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        else { sqlite3_close(db); return ([], [:], [:], false, [], 0, false) }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        // One-shot sequential read: cap SQLite page cache to 256 KB per worker connection (default is ~8 MB).
        sqlite3_exec(db, "PRAGMA cache_size = -256;", nil, nil, nil)

        let after = st.agyLastIdx ?? -1
        var lastDone = after
        var rawSteps: [RawAgyStep] = []

        let stepsOK = forEachAgyRow(
            db,
            "SELECT idx, metadata FROM steps WHERE step_type = 15 AND idx > ? ORDER BY idx",
            bind: Int64(after)
        ) { stmt in
            let idx = Int(sqlite3_column_int64(stmt, 0))
            guard let ptr = sqlite3_column_blob(stmt, 1) else { return false }
            let meta = PBView(base: ptr.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, 1)))
            guard let parsed = decodeStepMetadata(meta) else { return false }
            lastDone = idx
            if let step = parsed.step {
                rawSteps.append(step)
            }
            return true
        }
        guard stepsOK else {
            return ([], [:], [:], false, [], 0, false)
        }
        // Fast bailout: WAL changed (e.g. non-step-15 or still streaming) and we already have this DB's enum names.
        if rawSteps.isEmpty && st.agyNames != nil {
            st.agyLastIdx = lastDone
            return ([], [:], [:], false, [], 0, true)
        }

        let prevGenIdx = st.agyLastGenIdx
        let fullGenScan = prevGenIdx == nil
        let hadPrevNames = st.agyNames != nil
        let afterGen = prevGenIdx ?? -1
        var lastGenIdx = prevGenIdx
        var genRowsRead = 0
        var served: [String: String] = [:]
        var servedAt: [Int64: String] = [:]
        var names: [Int: [String: Int]] = fullGenScan ? [:] : (st.agyNames ?? [:])
        var addedNames: [(Int, String)] = []

        let namesOK = forEachAgyRow(
            db,
            "SELECT idx, data FROM gen_metadata WHERE idx > ? ORDER BY idx",
            bind: afterGen
        ) { stmt in
            genRowsRead += 1
            let rowIdx = sqlite3_column_int64(stmt, 0)
            if let current = lastGenIdx {
                if rowIdx > current { lastGenIdx = rowIdx }
            } else {
                lastGenIdx = rowIdx
            }
            guard let ptr = sqlite3_column_blob(stmt, 1) else { return true }
            let gen = PBView(base: ptr.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, 1)))
            decodeGenMetadata(gen, idx: rowIdx, served: &served, servedAt: &servedAt, names: &names, addedNames: &addedNames)
            return true
        }
        guard namesOK else {
            return ([], [:], [:], false, [], genRowsRead, false)
        }

        // If a gen_metadata row was pre-written while its step was still streaming, its idx may be at or below
        // prevGenIdx. Fetch only those missing rows to fill served/servedAt without re-counting names.
        if let prevGenIdx, !rawSteps.isEmpty {
            var missingGenIdxs = Set<Int64>()
            for step in rawSteps {
                if let rid = step.responseId, served[rid] != nil { continue }
                if let genIdx = step.generation, genIdx <= prevGenIdx, servedAt[genIdx] == nil {
                    missingGenIdxs.insert(genIdx)
                }
            }
            for genIdx in missingGenIdxs.sorted() {
                let lookupOK = forEachAgyRow(db, "SELECT idx, data FROM gen_metadata WHERE idx = ?", bind: genIdx) { stmt in
                    genRowsRead += 1
                    guard let ptr = sqlite3_column_blob(stmt, 1) else { return true }
                    let gen = PBView(base: ptr.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, 1)))
                    let rowIdx = sqlite3_column_int64(stmt, 0)
                    _ = decodeGenMetadataServed(gen, idx: rowIdx, served: &served, servedAt: &servedAt)
                    return true
                }
                guard lookupOK else {
                    return ([], [:], [:], false, [], genRowsRead, false)
                }
            }

            var unmatchedResponseIds = Set<String>()
            for step in rawSteps where step.generation == nil {
                if let rid = step.responseId, served[rid] == nil {
                    unmatchedResponseIds.insert(rid)
                }
            }
            if !unmatchedResponseIds.isEmpty {
                let fallbackOK = forEachAgyRow(
                    db,
                    "SELECT idx, data FROM gen_metadata WHERE idx <= ? ORDER BY idx DESC",
                    bind: prevGenIdx
                ) { stmt in
                    genRowsRead += 1
                    guard let ptr = sqlite3_column_blob(stmt, 1) else { return true }
                    let gen = PBView(base: ptr.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, 1)))
                    let rowIdx = sqlite3_column_int64(stmt, 0)
                    if let rid = decodeGenMetadataServed(gen, idx: rowIdx, served: &served, servedAt: &servedAt) {
                        unmatchedResponseIds.remove(rid)
                    }
                    return !unmatchedResponseIds.isEmpty
                }
                guard fallbackOK else {
                    return ([], [:], [:], false, [], genRowsRead, false)
                }
            }
        }

        st.agyLastIdx = lastDone
        st.agyLastGenIdx = lastGenIdx
        st.agyNames = names
        let replacedNames = fullGenScan && (hadPrevNames || !names.isEmpty)
        return (rawSteps, served, servedAt, replacedNames, addedNames, genRowsRead, true)
    }

    /// The same enum is sometimes logged under an alias ("gemini-3.8-flash-high" / "gemini-4-cp");
    /// label it by its most common name across all conversations.
    private func refreshAgyModelNames() {
        agyModelNameRefreshes += 1
        var totals: [Int: [String: Int]] = [:]
        for st in cache.files.values {
            for (id, counts) in st.agyNames ?? [:] {
                for (name, n) in counts { totals[id, default: [:]][name, default: 0] += n }
            }
        }
        for (id, counts) in totals {
            cache.agyModels[id] = counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }!.key
        }
    }

    /// Returns false on any SQLite error (e.g. busy while Antigravity writes), so the DB is retried.
    private static func forEachAgyRow(_ db: OpaquePointer?, _ sql: String, bind: Int64?, _ body: (OpaquePointer?) -> Bool) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        if let bind { sqlite3_bind_int64(stmt, 1, bind) }
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            if !body(stmt) { return true }
            rc = sqlite3_step(stmt)
        }
        return rc == SQLITE_DONE
    }

    // MARK: Zero-allocation protobuf decoders

    private struct StepDecodeResult {
        /// nil when completed (has timestamp 7) but missing start/usage/tokens; the outer function returns nil when still streaming (no timestamp 7).
        let step: RawAgyStep?
    }

    private static func decodeStepMetadata(_ meta: PBView) -> StepDecodeResult? {
        var startView: PBView?
        var endView: PBView?
        var usageView: PBView?
        var genView: PBView?
        var reqView: PBView?

        meta.forEachField { field, wire, _, bytes in
            guard wire == 2 else { return }
            switch field {
            case 1: if startView == nil { startView = bytes }
            case 7: if endView == nil { endView = bytes }
            case 9: if usageView == nil { usageView = bytes }
            case 20: if genView == nil { genView = bytes }
            case 24: if reqView == nil { reqView = bytes }
            default: break
            }
        }

        // Still streaming: no completed timestamp (.7) yet.
        guard let endView, let end = decodeTimestamp(endView) else { return nil }
        guard let startView, let start = decodeTimestamp(startView), let usageView else {
            return StepDecodeResult(step: nil)
        }

        var modelEnum: UInt64?
        var tokens: UInt64?
        var responseIdView: PBView?
        usageView.forEachField { field, wire, varint, bytes in
            switch (field, wire) {
            case (1, 0): if modelEnum == nil { modelEnum = varint }
            case (3, 0): if tokens == nil { tokens = varint }
            case (11, 2): if responseIdView == nil { responseIdView = bytes }
            default: break
            }
        }
        guard let tokens else { return StepDecodeResult(step: nil) }

        var generation: Int64?
        if let genView {
            var g: UInt64?
            genView.forEachField { field, wire, varint, _ in
                if field == 3, wire == 0, g == nil { g = varint }
            }
            generation = Int64(truncatingIfNeeded: g ?? 0)
        }

        var explicitRequested: String?
        if let reqView {
            var nameView: PBView?
            reqView.forEachField { field, wire, _, bytes in
                if field == 8, wire == 2, nameView == nil { nameView = bytes }
            }
            explicitRequested = nameView?.utf8String()
        }

        return StepDecodeResult(step: RawAgyStep(
            start: start,
            end: end,
            tokens: Int(truncatingIfNeeded: tokens),
            modelEnum: Int(truncatingIfNeeded: modelEnum ?? 0),
            explicitRequested: explicitRequested,
            responseId: responseIdView?.utf8String(),
            generation: generation
        ))
    }

    private static func decodeGenMetadata(
        _ gen: PBView,
        idx: Int64,
        served: inout [String: String],
        servedAt: inout [Int64: String],
        names: inout [Int: [String: Int]],
        addedNames: inout [(Int, String)]
    ) {
        var runView: PBView?
        var cfgView: PBView?
        gen.forEachField { field, wire, _, bytes in
            guard wire == 2 else { return }
            if field == 1, runView == nil { runView = bytes }
            else if field == 3, cfgView == nil { cfgView = bytes }
        }

        if let runView {
            _ = decodeGenRun(runView, idx: idx, served: &served, servedAt: &servedAt)
        }

        if let cfgView {
            var idVal: UInt64?
            var nameView: PBView?
            cfgView.forEachField { field, wire, varint, bytes in
                if field == 1, wire == 0, idVal == nil { idVal = varint }
                else if field == 28, wire == 2, nameView == nil { nameView = bytes }
            }
            if let id = idVal, let name = nameView?.utf8String() {
                let modelEnum = Int(truncatingIfNeeded: id)
                names[modelEnum, default: [:]][name, default: 0] += 1
                addedNames.append((modelEnum, name))
            }
        }
    }

    private static func decodeGenMetadataServed(
        _ gen: PBView,
        idx: Int64,
        served: inout [String: String],
        servedAt: inout [Int64: String]
    ) -> String? {
        var runView: PBView?
        gen.forEachField { field, wire, _, bytes in
            if field == 1, wire == 2, runView == nil { runView = bytes }
        }
        guard let runView else { return nil }
        return decodeGenRun(runView, idx: idx, served: &served, servedAt: &servedAt)
    }

    private static func decodeGenRun(
        _ runView: PBView,
        idx: Int64,
        served: inout [String: String],
        servedAt: inout [Int64: String]
    ) -> String? {
        var infoView: PBView?
        var modelView: PBView?
        runView.forEachField { field, wire, _, bytes in
            guard wire == 2 else { return }
            if field == 4, infoView == nil { infoView = bytes }
            else if field == 19, modelView == nil { modelView = bytes }
        }
        guard let model = modelView?.utf8String() else { return nil }
        servedAt[idx] = model
        guard let infoView else { return nil }
        var ridView: PBView?
        infoView.forEachField { field, wire, _, bytes in
            if field == 11, wire == 2, ridView == nil { ridView = bytes }
        }
        guard let rid = ridView?.utf8String() else { return nil }
        served[rid] = model
        return rid
    }

    private static func decodeTimestamp(_ view: PBView) -> Double? {
        var sec: UInt64?
        var nanos: UInt64?
        view.forEachField { field, wire, varint, _ in
            guard wire == 0 else { return }
            if field == 1, sec == nil { sec = varint }
            else if field == 2, nanos == nil { nanos = varint }
        }
        guard let sec else { return nil }
        return Double(sec) + Double(nanos ?? 0) / 1e9
    }
}

/// Zero-allocation protobuf wire view over a raw byte slice.
struct PBView {
    let base: UnsafePointer<UInt8>
    let count: Int

    @inline(__always)
    func utf8String() -> String? {
        String(bytes: UnsafeBufferPointer(start: base, count: count), encoding: .utf8)
    }

    @inline(__always)
    func forEachField(_ body: (_ field: Int, _ wireType: UInt64, _ varint: UInt64, _ bytes: PBView) -> Void) {
        var i = 0
        @inline(__always) func readVarint() -> UInt64? {
            var r: UInt64 = 0
            var s: UInt64 = 0
            while i < count, s < 64 {
                let c = base[i]
                i += 1
                r |= UInt64(c & 0x7F) << s
                s += 7
                if c < 0x80 { return r }
            }
            return nil
        }

        while i < count, let key = readVarint() {
            let field = Int(key >> 3)
            let wire = key & 7
            switch wire {
            case 0:
                guard let v = readVarint() else { return }
                body(field, 0, v, PBView(base: base, count: 0))
            case 1:
                if i + 8 > count { return }
                i += 8
            case 5:
                if i + 4 > count { return }
                i += 4
            case 2:
                guard let n = readVarint(), n <= UInt64(count - i) else { return }
                let len = Int(n)
                body(field, 2, 0, PBView(base: base + i, count: len))
                i += len
            default:
                return
            }
        }
    }
}
