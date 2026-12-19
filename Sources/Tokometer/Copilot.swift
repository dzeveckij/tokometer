import Darwin
import Foundation

/// GitHub Copilot CLI keeps each session in $COPILOT_HOME/session-state/<id>/events.jsonl
/// (default ~/.copilot). Every model call adds a `session.usage_record` event:
///   {"type":"session.usage_record", "data":{"usage":{"model", "provider", "isByok",
///    "outputTokens" (reasoning included), "duration" (ms, the call only, not tools),
///    "accounting":{"usageId"}}}, "id", "timestamp": <ISO, when the call ended>}
extension Scanner {
    func resolvedCopilotSessionsDir() -> URL {
        let home = copilotHome
            ?? ProcessInfo.processInfo.environment["COPILOT_HOME"].map { URL(fileURLWithPath: $0) }
            ?? self.home.appendingPathComponent(".copilot")
        return home.appendingPathComponent("session-state")
    }

    func scanCopilot(cutoff: Date, seenKeys: inout Set<String>?, now: Double, _ out: inout [Sample]) {
        let sessionsPath = resolvedCopilotSessionsDir().path
        guard let dp = opendir(sessionsPath) else { return }
        defer { closedir(dp) }

        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [(path: String, size: UInt64, state: FileState)] = []

        while let ent = readdir(dp) {
            let namePtr = withUnsafePointer(to: &ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { $0 }
            }
            // Like contentsOfDirectory: every entry except "." and "..".
            if namePtr[0] == 0x2E, namePtr[1] == 0 || (namePtr[1] == 0x2E && namePtr[2] == 0) { continue }
            let path = sessionsPath + "/" + String(cString: namePtr) + "/events.jsonl"
            guard let info = fastStat(path) else { continue }
            note(.copilot, changed: info.mtime, path: path)
            if info.mtime < cutoffUnix {
                cache.files[path] = nil
                continue
            }
            seenKeys?.insert(path)
            var st = cache.files[path] ?? FileState()
            if st.size == info.size { continue }
            if info.size < st.offset { st = FileState() }
            st.size = info.size
            jobs.append((path, info.size, st))
        }

        processCopilotJobs(jobs, now: now, &out)
    }

    func scanCopilot(cutoff: Date, _ out: inout [Sample]) {
        var ignored: Set<String>? = nil
        scanCopilot(cutoff: cutoff, seenKeys: &ignored, now: Date().timeIntervalSince1970, &out)
    }

    func scanCopilotPaths(_ paths: Set<String>, cutoff: Date, now: Double, _ out: inout [Sample]) {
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
        processCopilotJobs(jobs, now: now, &out)
    }

    private func processCopilotJobs(_ jobs: [(path: String, size: UInt64, state: FileState)], now: Double, _ out: inout [Sample]) {
        guard !jobs.isEmpty else { return }
        var results = [(state: FileState, items: [(Sample, String?)])?](repeating: nil, count: jobs.count)
        results.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            parallelForWithBuffer(count: jobs.count) { i, buffer in
                var st = jobs[i].state
                var items: [(Sample, String?)] = []
                st.offset = forEachLine(path: jobs[i].path, from: st.offset, buffer: buffer) { line in
                    Scanner.handleCopilotLine(line, &items)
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

    private static func handleCopilotLine(_ line: UnsafeRawBufferPointer, _ items: inout [(Sample, String?)]) {
        // The event type comes first; other events can be huge.
        let head = UnsafeRawBufferPointer(rebasing: line.prefix(200))
        guard bytesContains(head, "\"session.usage_record\""),
              let event = Scanner.decodeJSON(line),
              let s = Scanner.copilotSample(event) else { return }
        // Forked sessions copy usage with its accounting id, so this counts each call once.
        let usage = (event["data"] as? [String: Any])?["usage"] as? [String: Any]
        let id = (usage?["accounting"] as? [String: Any])?["usageId"] as? String ?? event["id"] as? String
        items.append((s, id.map { "copilot:\($0)" }))
    }

    static func copilotSample(_ event: [String: Any]) -> Sample? {
        guard event["type"] as? String == "session.usage_record",
              let usage = (event["data"] as? [String: Any])?["usage"] as? [String: Any],
              let model = usage["model"] as? String,
              let tokens = (usage["outputTokens"] as? NSNumber)?.intValue,
              let ms = (usage["duration"] as? NSNumber)?.doubleValue,
              let iso = event["timestamp"] as? String, let end = parseISO(iso) else { return nil }
        // Your own API key can reach the same model through a much faster or slower provider.
        let byok = (usage["isByok"] as? NSNumber)?.boolValue == true
        let name = byok ? (usage["provider"] as? String).map { "\($0)/\(model)" } ?? model : model
        return Sample(source: .copilot, model: name, end: end, duration: ms / 1000, tokens: tokens)
    }
}
