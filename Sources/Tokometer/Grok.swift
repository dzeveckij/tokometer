import Foundation

/// Grok Build keeps each session under $GROK_HOME/sessions/<encoded-cwd>/<session-id>/ (default
/// ~/.grok). `updates.jsonl` is the session's event log; when a turn ends it gets a
/// `turn_completed` update whose usage has, per backend model:
///   outputTokens (including reasoning), apiDurationMs (time in model calls, not tools), modelCalls.
/// Grok doesn't log individual model calls, so a sample is one turn of one model: its tokens
/// over its API time, which is the token-weighted speed of that turn's calls.
extension Scanner {
    func resolvedGrokSessionsDir() -> URL {
        let home = grokHome
            ?? ProcessInfo.processInfo.environment["GROK_HOME"].map { URL(fileURLWithPath: $0) }
            ?? self.home.appendingPathComponent(".grok")
        return home.appendingPathComponent("sessions")
    }

    func scanGrok(cutoff: Date, seenKeys: inout Set<String>?, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [(path: String, size: UInt64, state: FileState)] = []

        fastWalkFiles(root: resolvedGrokSessionsDir().path, matchName: { $0 == "updates.jsonl" }) { file in
            let key = file.path
            note(.grok, changed: file.mtime, path: key)
            if file.mtime < cutoffUnix {
                cache.files[key] = nil
                return
            }
            seenKeys?.insert(key)
            var st = cache.files[key] ?? FileState()
            if st.size == file.size { return }
            if file.size < st.offset { st = FileState() }
            st.size = file.size
            jobs.append((key, file.size, st))
        }

        processGrokJobs(jobs, now: now, &out)
    }

    func scanGrok(cutoff: Date, _ out: inout [Sample]) {
        var ignored: Set<String>? = nil
        scanGrok(cutoff: cutoff, seenKeys: &ignored, now: Date().timeIntervalSince1970, &out)
    }

    func scanGrokPaths(_ paths: Set<String>, cutoff: Date, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [(path: String, size: UInt64, state: FileState)] = []
        for path in paths.sorted() {
            guard let info = fastStat(path) else { cache.files[path] = nil; continue }
            if info.mtime < cutoffUnix { cache.files[path] = nil; continue }
            var st = cache.files[path] ?? FileState()
            if st.size == info.size { continue }
            if info.size < st.offset { st = FileState() }
            st.size = info.size
            jobs.append((path, info.size, st))
        }
        processGrokJobs(jobs, now: now, &out)
    }

    private func processGrokJobs(_ jobs: [(path: String, size: UInt64, state: FileState)], now: Double, _ out: inout [Sample]) {
        guard !jobs.isEmpty else { return }
        var results = [(state: FileState, items: [(Sample, String?)])?](repeating: nil, count: jobs.count)
        results.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            parallelForWithBuffer(count: jobs.count) { i, buffer in
                var st = jobs[i].state
                var items: [(Sample, String?)] = []
                st.offset = forEachLine(path: jobs[i].path, from: st.offset, buffer: buffer) { line in
                    Scanner.handleGrokLine(line, &st, &items)
                }
                ptr[i] = (st, items)
            }
        }
        for i in jobs.indices {
            guard let res = results[i] else { continue }
            if !ephemeral { cache.files[jobs[i].path] = res.state }
            for (sample, id) in res.items {
                add(sample, id: id, now: now, &out)
            }
        }
    }

    private static func handleGrokLine(_ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [(Sample, String?)]) {
        // The update kind sits near the start of the line; tool output can make lines huge.
        let head = UnsafeRawBufferPointer(rebasing: line.prefix(400))
        if bytesContains(head, "\"user_message_chunk\"") {
            // The model the user picked, e.g. "grok-4.7" (answered by "grok-4.7-build").
            if let obj = Scanner.decodeJSON(line), let params = obj["params"] as? [String: Any],
               let update = params["update"] as? [String: Any],
               let meta = update["_meta"] as? [String: Any], let model = meta["modelId"] as? String {
                st.model = model
            }
            return
        }
        guard bytesContains(head, "\"turn_completed\""), let obj = Scanner.decodeJSON(line),
              let params = obj["params"] as? [String: Any],
              let update = params["update"] as? [String: Any],
              let usage = update["usage"] as? [String: Any] else { return }
        let meta = params["_meta"] as? [String: Any]
        guard let endMs = (meta?["agentTimestampMs"] as? NSNumber)?.doubleValue
                ?? (obj["timestamp"] as? NSNumber).map({ $0.doubleValue * 1000 }) else { return }
        let turn = update["prompt_id"] as? String ?? meta?["eventId"] as? String ?? "\(endMs)"

        var perModel = usage["modelUsage"] as? [String: [String: Any]] ?? [:]
        if perModel.isEmpty, let model = st.model { perModel = [model: usage] }
        for (model, u) in perModel {
            guard let tokens = (u["outputTokens"] as? NSNumber)?.intValue,
                  let apiMs = (u["apiDurationMs"] as? NSNumber)?.doubleValue else { continue }
            items.append((
                Sample(source: .grok, model: model, end: endMs / 1000, duration: apiMs / 1000, tokens: tokens,
                       requested: st.model != nil && st.model != model ? st.model : nil),
                "grok:\(turn):\(model)"
            ))
        }
    }
}
