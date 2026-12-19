import Foundation

/// pi (pi-coding-agent) and its fork OMP (oh-my-pi) write the same session format:
///   <agent dir>/sessions/<encoded cwd>/<timestamp>_<id>.jsonl   (OMP sub-agents: <session>/<name>.jsonl)
/// with agent dirs ~/.pi/agent ($PI_CODING_AGENT_DIR) and ~/.omp/agent. Each model call is a
///   {"type":"message", "timestamp": <ISO, written when the call ends>,
///    "message": {"role":"assistant", "provider", "model", "usage": {"output", ...},
///                "stopReason", "timestamp": <ms, call start>, "duration"?, "completedAt"?}}
/// entry; `output` already includes reasoning. OMP adds duration/completedAt; for pi the entry's
/// own timestamp marks the end (it's written before any tool runs).
extension Scanner {
    func resolvedPiAgentDirs() -> [(URL, Source)] {
        let env = ProcessInfo.processInfo.environment["PI_CODING_AGENT_DIR"].map { URL(fileURLWithPath: $0) }
        return [
            (piDir ?? env ?? home.appendingPathComponent(".pi/agent"), .pi),
            (ompDir ?? home.appendingPathComponent(".omp/agent"), .omp),
        ]
    }

    func scanPiAgents(cutoff: Date, seenKeys: inout Set<String>?, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [(path: String, source: Source, size: UInt64, state: FileState)] = []

        for (agentDir, source) in resolvedPiAgentDirs() {
            fastWalkFiles(root: agentDir.appendingPathComponent("sessions").path, matchName: { $0.hasSuffix(".jsonl") }) { file in
                let key = file.path
                note(source, changed: file.mtime, path: key)
                if file.mtime < cutoffUnix {
                    cache.files[key] = nil
                    return
                }
                seenKeys?.insert(key)
                var st = cache.files[key] ?? FileState()
                if st.size == file.size { return }
                if file.size < st.offset { st = FileState() }
                st.size = file.size
                jobs.append((key, source, file.size, st))
            }
        }

        processPiJobs(jobs, now: now, &out)
    }

    func scanPiAgents(cutoff: Date, _ out: inout [Sample]) {
        var ignored: Set<String>? = nil
        scanPiAgents(cutoff: cutoff, seenKeys: &ignored, now: Date().timeIntervalSince1970, &out)
    }

    func scanPiAgentPaths(_ entries: [(path: String, source: Source)], cutoff: Date, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [(path: String, source: Source, size: UInt64, state: FileState)] = []
        for (path, source) in entries.sorted(by: { $0.path < $1.path }) {
            guard let info = fastStat(path) else { cache.files[path] = nil; continue }
            if info.mtime < cutoffUnix { cache.files[path] = nil; continue }
            var st = cache.files[path] ?? FileState()
            if st.size == info.size { continue }
            if info.size < st.offset { st = FileState() }
            st.size = info.size
            jobs.append((path, source, info.size, st))
        }
        processPiJobs(jobs, now: now, &out)
    }

    private func processPiJobs(_ jobs: [(path: String, source: Source, size: UInt64, state: FileState)], now: Double, _ out: inout [Sample]) {
        guard !jobs.isEmpty else { return }
        let order = jobs.indices.sorted {
            let a = jobs[$0].size >= jobs[$0].state.offset ? jobs[$0].size - jobs[$0].state.offset : 0
            let b = jobs[$1].size >= jobs[$1].state.offset ? jobs[$1].size - jobs[$1].state.offset : 0
            return a > b
        }
        var results = [(state: FileState, items: [(Sample, String?)])?](repeating: nil, count: jobs.count)
        results.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            parallelForWithBuffer(count: order.count) { slot, buffer in
                let i = order[slot]
                var st = jobs[i].state
                var items: [(Sample, String?)] = []
                let source = jobs[i].source
                st.offset = forEachLine(path: jobs[i].path, from: st.offset, buffer: buffer) { line in
                    Scanner.handlePiLine(line, source, &items)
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

    private static func handlePiLine(_ line: UnsafeRawBufferPointer, _ source: Source, _ items: inout [(Sample, String?)]) {
        // Role sits near the start; tool results can make other lines huge.
        let head = UnsafeRawBufferPointer(rebasing: line.prefix(400))
        guard bytesContains(head, "\"type\":\"message\""), bytesContains(head, "\"role\":\"assistant\"") else { return }

        // Fast zero-allocation JSON scan (skips huge "content" arrays); falls back to JSONSerialization on escapes/unusual numbers.
        var entryIdSlice: UnsafeRawBufferPointer?
        var entryIsoSlice: UnsafeRawBufferPointer?
        var messageSlice: UnsafeRawBufferPointer?
        var isMessageType = false
        var needsFallback = false

        let topOK = scanJSONObjectUntil(line) { key, val in
            switch key.count {
            case 2:
                if bytesEqual(key, "id") {
                    entryIdSlice = unescapedJSONString(val, needsFallback: &needsFallback)
                }
            case 4:
                if bytesEqual(key, "type") {
                    if let s = unescapedJSONString(val, needsFallback: &needsFallback) {
                        isMessageType = bytesEqual(s, "message")
                    }
                }
            case 7:
                if bytesEqual(key, "message") {
                    messageSlice = val
                }
            case 9:
                if bytesEqual(key, "timestamp") {
                    entryIsoSlice = unescapedJSONString(val, needsFallback: &needsFallback)
                }
            default:
                break
            }
            if needsFallback { return false }
            return !(isMessageType && entryIdSlice != nil && entryIsoSlice != nil && messageSlice != nil)
        }

        if !topOK || needsFallback {
            handlePiFallback(line, source, &items)
            return
        }
        // Like piSample: the head filter above is the only check on "type"; the message decides.
        guard let msgRaw = messageSlice, msgRaw.first == 0x7B else { return }

        var isAssistant = false
        var modelSlice: UnsafeRawBufferPointer?
        var providerSlice: UnsafeRawBufferPointer?
        var stopReasonSlice: UnsafeRawBufferPointer?
        var responseIdSlice: UnsafeRawBufferPointer?
        var startMs: Double?
        var completedAtMs: Double?
        var durationMs: Double?
        var usageSlice: UnsafeRawBufferPointer?
        var msgFallback = false

        let msgOK = scanJSONObjectUntil(msgRaw) { key, val in
            switch key.count {
            case 4:
                if bytesEqual(key, "role") {
                    if let s = unescapedJSONString(val, needsFallback: &msgFallback) {
                        isAssistant = bytesEqual(s, "assistant")
                    }
                }
            case 5:
                if bytesEqual(key, "model") {
                    modelSlice = unescapedJSONString(val, needsFallback: &msgFallback)
                } else if bytesEqual(key, "usage") {
                    usageSlice = val
                }
            case 8:
                if bytesEqual(key, "provider") {
                    providerSlice = unescapedJSONString(val, needsFallback: &msgFallback)
                } else if bytesEqual(key, "duration") {
                    if let v = parseJSONDouble(val) { durationMs = v }
                    else if !bytesEqual(val, "null") { msgFallback = true }
                }
            case 9:
                if bytesEqual(key, "timestamp") {
                    if let v = parseJSONDouble(val) { startMs = v }
                    else if !bytesEqual(val, "null") { msgFallback = true }
                }
            case 10:
                if bytesEqual(key, "stopReason") {
                    stopReasonSlice = unescapedJSONString(val, needsFallback: &msgFallback)
                } else if bytesEqual(key, "responseId") {
                    responseIdSlice = unescapedJSONString(val, needsFallback: &msgFallback)
                }
            case 11:
                if bytesEqual(key, "completedAt") {
                    if let v = parseJSONDouble(val) { completedAtMs = v }
                    else if !bytesEqual(val, "null") { msgFallback = true }
                }
            default:
                break
            }
            return !msgFallback
        }

        if !msgOK || msgFallback {
            handlePiFallback(line, source, &items)
            return
        }
        guard isAssistant, let modelSlice, let start = startMs,
              let usageRaw = usageSlice, usageRaw.first == 0x7B else { return }
        if let stop = stopReasonSlice, (bytesEqual(stop, "error") || bytesEqual(stop, "aborted")) { return }

        var tokens: Int?
        var usageFallback = false
        let usageOK = scanJSONObjectUntil(usageRaw) { key, val in
            if key.count == 6, bytesEqual(key, "output") {
                if let n = parseJSONInt(val) { tokens = n }
                else if !bytesEqual(val, "null") { usageFallback = true }
                return false
            }
            return true
        }
        if !usageOK || usageFallback {
            handlePiFallback(line, source, &items)
            return
        }
        guard let tokens else { return }

        let end: Double
        if let done = completedAtMs {
            end = done
        } else if let ms = durationMs {
            end = start + ms
        } else if let iso = entryIsoSlice, let base = iso.baseAddress,
                  let t = parseISO(base.assumingMemoryBound(to: UInt8.self), count: iso.count) {
            end = t * 1000
        } else {
            return
        }

        let model = stringFromBytes(modelSlice)
        let name = providerSlice.map { "\(stringFromBytes($0))/\(model)" } ?? model
        let s = Sample(source: source, model: name, end: end / 1000, duration: (end - start) / 1000, tokens: tokens)
        let id = responseIdSlice.map(stringFromBytes)
            ?? "\(entryIdSlice.map(stringFromBytes) ?? ""):\(Int(s.end * 1000))"
        items.append((s, "\(source.rawValue):\(id)"))
    }

    private static func handlePiFallback(_ line: UnsafeRawBufferPointer, _ source: Source, _ items: inout [(Sample, String?)]) {
        guard let entry = Scanner.decodeJSON(line), let s = Scanner.piSample(entry, source: source) else { return }
        // Forked sessions copy entries with their ids and timestamps, so this dedupes them.
        let id = (entry["message"] as? [String: Any])?["responseId"] as? String
            ?? "\(entry["id"] as? String ?? ""):\(Int(s.end * 1000))"
        items.append((s, "\(source.rawValue):\(id)"))
    }

    static func piSample(_ entry: [String: Any], source: Source) -> Sample? {
        guard let m = entry["message"] as? [String: Any], m["role"] as? String == "assistant",
              let model = m["model"] as? String,
              let start = (m["timestamp"] as? NSNumber)?.doubleValue,
              let usage = m["usage"] as? [String: Any],
              let tokens = (usage["output"] as? NSNumber)?.intValue else { return nil }
        if let stop = m["stopReason"] as? String, stop == "error" || stop == "aborted" { return nil }

        let end: Double
        if let done = (m["completedAt"] as? NSNumber)?.doubleValue {
            end = done
        } else if let ms = (m["duration"] as? NSNumber)?.doubleValue {
            end = start + ms
        } else if let iso = entry["timestamp"] as? String, let t = parseISO(iso) {
            end = t * 1000
        } else {
            return nil
        }
        // Both tools reach the same model through many providers, which differ a lot in speed.
        let name = (m["provider"] as? String).map { "\($0)/\(model)" } ?? model
        return Sample(source: source, model: name, end: end / 1000, duration: (end - start) / 1000, tokens: tokens)
    }
}
