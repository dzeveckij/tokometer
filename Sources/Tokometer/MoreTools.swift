import Foundation
import SQLite3

/// Tools that need no more than "where are the logs" and "how to read one reply". To add one, add a
/// `Source`, an entry in `logTools()` and its reader, then bump `History.currentImport`.
///
/// A reply only counts when the log has its output tokens and how long the call took.
struct LogTool {
    typealias Reply = (Sample, String?)

    enum Reader {
        /// Text that is only appended to; called for each new line.
        case lines((UnsafeRawBufferPointer, inout FileState, inout [Reply]) -> Void)
        /// JSON that is rewritten as a whole; called when it changed.
        case document(([String: Any]) -> [Reply])
        /// `sessions.db`; called when it changed with the lookback cutoff. nil = couldn't be read.
        case database((OpaquePointer?, Double, inout FileState) -> [Reply]?)
    }

    let source: Source
    let dir: URL
    var matches: (String) -> Bool = { $0 == "sessions.db" }
    let reader: Reader
}

extension Scanner {
    func logTools() -> [LogTool] {
        func dir(_ env: String, _ fallback: String, _ sub: String) -> URL {
            (ProcessInfo.processInfo.environment[env].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(fallback))
                .appendingPathComponent(sub)
        }
        let jsonl = { (name: String) in name.hasSuffix(".jsonl") }
        return [
            LogTool(source: .gemini, dir: home.appendingPathComponent(".gemini/tmp"),
                    matches: { $0.hasPrefix("session-") && $0.hasSuffix(".jsonl") }, reader: .lines(Scanner.geminiLine)),
            LogTool(source: .qwen, dir: dir("QWEN_HOME", ".qwen", "projects"), matches: jsonl, reader: .lines(Scanner.qwenLine)),
            LogTool(source: .kimi, dir: dir("KIMI_CODE_HOME", ".kimi-code", "sessions"),
                    matches: { $0 == "wire.jsonl" }, reader: .lines(Scanner.kimiLine)),
            LogTool(source: .cline, dir: dir("CLINE_DIR", ".cline", "data/sessions"),
                    matches: { $0.hasSuffix(".messages.json") }, reader: .document(Scanner.clineReplies)),
            LogTool(source: .junie, dir: dir("JUNIE_HOME", ".junie", "sessions"),
                    matches: { $0 == "events.jsonl" }, reader: .lines(Scanner.junieLine)),
            // Rotated logs (agent.log.1) too, for the history import.
            LogTool(source: .hermes, dir: dir("HERMES_HOME", ".hermes", "logs"),
                    matches: { $0 == "agent.log" || $0.hasPrefix("agent.log.") }, reader: .lines(Scanner.hermesLine)),
            LogTool(source: .goose, dir: xdgDataDir().appendingPathComponent("goose/sessions"), reader: .database(Scanner.gooseReplies)),
            LogTool(source: .devin, dir: xdgDataDir().appendingPathComponent("devin/cli"), reader: .database(Scanner.devinReplies)),
        ]
    }

    // MARK: Scanning

    func scanLogTools(cutoff: Date, seenKeys: inout Set<String>?, now: Double, _ out: inout [Sample]) {
        var found: [(path: String, tool: LogTool)] = []
        for tool in logTools() {
            func visit(_ path: String, _ mtime: Double) {
                // Hermes logs far more than replies, so a change without any says nothing about the format.
                note(tool.source, changed: tool.source == .hermes ? 0 : mtime, path: path)
                if mtime >= cutoff.timeIntervalSince1970 { seenKeys?.insert(path) }
                found.append((path, tool))
            }
            if case .database = tool.reader {
                let path = tool.dir.appendingPathComponent("sessions.db").path
                if let stamp = databaseStamp(path) { visit(path, stamp) }
            } else {
                fastWalkFiles(root: tool.dir.path, matchName: tool.matches) { visit($0.path, $0.mtime) }
            }
        }
        readLogs(found, cutoff: cutoff, now: now, &out)
    }

    /// Reads what's new in the given logs.
    func readLogs(_ logs: [(path: String, tool: LogTool)], cutoff: Date, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        var jobs: [(path: String, read: (UnsafeRawBufferPointer, inout FileState, inout [LogTool.Reply]) -> Void, state: FileState)] = []
        for (path, tool) in logs.sorted(by: { $0.path < $1.path }) {
            var isDatabase = false
            if case .database = tool.reader { isDatabase = true }
            guard let info = fastStat(path), let stamp = isDatabase ? databaseStamp(path) : info.mtime, stamp >= cutoffUnix else {
                cache.files[path] = nil
                continue
            }
            var st = cache.files[path] ?? FileState()
            switch tool.reader {
            case .lines(let read):
                if st.size == info.size { continue }
                if info.size < st.offset { st = FileState() }
                st.size = info.size
                jobs.append((path, read, st))
            case .document(let read):
                if st.stamp == stamp, st.size == info.size { continue }
                autoreleasepool {
                    // Unreadable = caught while being rewritten; the finished write changes it again.
                    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                          let doc = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                    for (sample, id) in read(doc) { add(sample, id: id, now: now, &out) }
                    st.stamp = stamp
                    st.size = info.size
                    if !ephemeral { cache.files[path] = st }
                }
            case .database(let read):
                if st.stamp == stamp { continue }
                let replies = withDatabase(path) { read($0, cutoffUnix, &st) }
                noteQuery(tool.source, path: path, ok: replies != nil)
                guard let replies else { continue }
                for (sample, id) in replies { add(sample, id: id, now: now, &out) }
                st.stamp = stamp
                if !ephemeral { cache.files[path] = st }
            }
        }
        guard !jobs.isEmpty else { return }

        var results = [(state: FileState, items: [LogTool.Reply])?](repeating: nil, count: jobs.count)
        results.withUnsafeMutableBufferPointer { buf in
            let ptr = buf.baseAddress!
            parallelForWithBuffer(count: jobs.count) { i, buffer in
                var st = jobs[i].state
                var items: [LogTool.Reply] = []
                st.offset = forEachLine(path: jobs[i].path, from: st.offset, buffer: buffer) { line in
                    autoreleasepool { jobs[i].read(line, &st, &items) }
                }
                ptr[i] = (st, items)
            }
        }
        for i in jobs.indices {
            guard let res = results[i] else { continue }
            if !ephemeral { cache.files[jobs[i].path] = res.state }
            for (sample, id) in res.items { add(sample, id: id, now: now, &out) }
        }
    }

    /// When a SQLite database last changed, counting its write-ahead log.
    func databaseStamp(_ path: String) -> Double? {
        fastMtime(path).map { max($0, fastMtime(path + "-wal") ?? 0) }
    }

    private func withDatabase<T>(_ path: String, _ body: (OpaquePointer?) -> T?) -> T? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2("file:\(path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 1000)
        return body(db)
    }

    // MARK: Readers

    private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

    /// The same model can be much faster or slower through another provider, so keep it in the name.
    private static func label(_ model: String, _ provider: String?, own: String) -> String {
        guard let provider, !provider.isEmpty, provider != own, provider != "unknown" else { return model }
        return "\(provider)/\(model)"
    }

    /// Gemini CLI: ~/.gemini/tmp/<project>/chats/session-*.jsonl, one message per line, written when the
    /// reply is complete. A message is written again, under the same id, once its tools are done; those
    /// carry their own finish time. `output` leaves out `thoughts`.
    static func geminiLine(_ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [LogTool.Reply]) {
        guard let obj = decodeJSON(line) else { return }
        for m in (obj["$set"] as? [String: Any])?["messages"] as? [[String: Any]] ?? [obj] {
            guard let end = (m["timestamp"] as? String).flatMap(parseISO) else { continue }
            if m["type"] as? String == "user" {
                st.lastInput = end
            } else if m["type"] as? String == "gemini" {
                if let start = st.lastInput, let id = m["id"] as? String, let model = m["model"] as? String,
                   let tokens = m["tokens"] as? [String: Any], let output = number(tokens["output"]) {
                    items.append((Sample(source: .gemini, model: model, end: end, duration: end - start,
                                         tokens: Int(output + (number(tokens["thoughts"]) ?? 0))), "gemini:\(id)"))
                }
                let toolsDone = (m["toolCalls"] as? [[String: Any]] ?? []).compactMap { ($0["timestamp"] as? String).flatMap(parseISO) }
                st.lastInput = max(end, toolsDone.max() ?? end)
            }
        }
    }

    /// Qwen Code: ~/.qwen/projects/<project>/chats/*.jsonl has an `api_response` event per model call.
    static func qwenLine(_ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [LogTool.Reply]) {
        guard bytesContains(line, "\"qwen-code.api_response\""),
              let e = (decodeJSON(line)?["systemPayload"] as? [String: Any])?["uiEvent"] as? [String: Any],
              e["event.name"] as? String == "qwen-code.api_response",
              // Side requests, such as summaries and permission checks.
              e["timing_excluded"] as? Bool != true, e["permission_classifier"] as? Bool != true,
              let model = e["model"] as? String, let ms = number(e["duration_ms"]),
              let end = (e["event.timestamp"] as? String).flatMap(parseISO),
              let output = number(e["output_token_count"]) else { return }
        // Gemini reports thoughts on top of the output, other providers inside it; the total tells which.
        let thoughts = number(e["thoughts_token_count"]) ?? 0
        let onTop = (number(e["total_token_count"]) ?? 0) > (number(e["input_token_count"]) ?? 0) + output
        items.append((Sample(source: .qwen, model: model, end: end, duration: ms / 1000, tokens: Int(onTop ? output + thoughts : output)),
                      (e["response_id"] as? String).map { "qwen:\($0)" }))
    }

    /// Kimi Code: ~/.kimi-code/sessions/<workspace>/<session>/agents/<agent>/wire.jsonl. `llm.request` or
    /// `step.begin` starts a call and `usage.record` is written when the reply is in, before its tools run.
    static func kimiLine(_ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [LogTool.Reply]) {
        guard bytesContains(line, "\"llm.request\"") || bytesContains(line, "\"step.begin\"") || bytesContains(line, "\"usage.record\""),
              let obj = decodeJSON(line), let ms = number(obj["time"]) else { return }
        // Models can be placeholders like "__kimi_env_model__".
        let model = (obj["model"] as? String).map { $0.hasPrefix("kimi-code/") ? String($0.dropFirst(10)) : $0 }
            .flatMap { $0.isEmpty || $0.hasPrefix("__") ? nil : $0 }
        switch obj["type"] as? String {
        case "llm.request":
            st.lastInput = ms / 1000
            st.model = model ?? st.model
        case "context.append_loop_event":
            if (obj["event"] as? [String: Any])?["type"] as? String == "step.begin" { st.lastInput = ms / 1000 }
        case "usage.record":
            // Other scopes repeat or summarize usage.
            guard obj["usageScope"] as? String == "turn", let start = st.lastInput else { return }
            st.lastInput = nil
            guard let output = number((obj["usage"] as? [String: Any])?["output"]), let model = model ?? st.model else { return }
            items.append((Sample(source: .kimi, model: model, end: ms / 1000, duration: ms / 1000 - start, tokens: Int(output)),
                          "kimi:\(Int(ms)):\(Int(output))"))
        default: break
        }
    }

    /// Cline: ~/.cline/data/sessions/<id>/<id>.messages.json. Each message is stamped when it's complete:
    /// a prompt when sent, a tool result when the tool is done, a reply when its stream ends.
    static func clineReplies(_ doc: [String: Any]) -> [LogTool.Reply] {
        var replies: [LogTool.Reply] = []
        var previous: Double?
        for m in doc["messages"] as? [[String: Any]] ?? [] {
            guard let ts = number(m["ts"]) else { continue }
            if m["role"] as? String == "assistant", let start = previous,
               let output = number((m["metrics"] as? [String: Any])?["outputTokens"]),
               let info = m["modelInfo"] as? [String: Any], let model = info["id"] as? String {
                replies.append((Sample(source: .cline, model: label(model, info["provider"] as? String, own: "cline"),
                                       end: ts / 1000, duration: (ts - start) / 1000, tokens: Int(output)),
                                "cline:\(m["id"] as? String ?? "\(Int(ts))")"))
            }
            previous = ts
        }
        return replies
    }

    /// Junie: ~/.junie/sessions/<id>/events.jsonl logs each model call when it ends, with its `time` in ms.
    static func junieLine(_ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [LogTool.Reply]) {
        guard bytesContains(line, "\"LlmResponseMetadataEvent\""), let obj = decodeJSON(line), let ms = number(obj["timestampMs"]),
              let event = (obj["event"] as? [String: Any])?["agentEvent"] as? [String: Any],
              event["kind"] as? String == "LlmResponseMetadataEvent" else { return }
        for (i, usage) in (event["modelUsage"] as? [[String: Any]] ?? []).enumerated() {
            guard let model = usage["model"] as? String, let output = number(usage["outputTokens"]), let took = number(usage["time"]) else { continue }
            items.append((Sample(source: .junie, model: model, end: ms / 1000, duration: took / 1000, tokens: Int(output)),
                          "junie:\(Int(ms)):\(model):\(Int(output)):\(i)"))
        }
    }

    private static let hermesTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"   // local time
        return f
    }()

    /// Hermes: ~/.hermes/logs/agent.log has a line per model call:
    ///   2026-10-12 16:38:13,024 INFO [<session>] agent.conversation_loop: API call #69: model=m provider=p in=243703 out=1521 total=245224 latency=30.2s
    static func hermesLine(_ line: UnsafeRawBufferPointer, _ st: inout FileState, _ items: inout [LogTool.Reply]) {
        guard bytesContains(line, " agent.conversation_loop: API call #") else { return }
        let text = stringFromBytes(line)
        guard let end = hermesTime.date(from: String(text.prefix(23)))?.timeIntervalSince1970,
              let call = text.range(of: ": API call #") else { return }
        var fields: [Substring: String] = [:]
        for word in text[call.upperBound...].split(separator: " ") {
            guard let eq = word.firstIndex(of: "=") else { continue }
            fields[word[..<eq]] = String(word[word.index(after: eq)...])
        }
        guard let model = fields["model"], let output = fields["out"].flatMap(Int.init),
              let latency = fields["latency"].flatMap({ Double($0.dropLast()) }) else { return }
        items.append((Sample(source: .hermes, model: label(model, fields["provider"], own: "hermes"), end: end, duration: latency, tokens: output),
                      "hermes:\(end):\(output)"))
    }

    /// Goose: `messages.metadata_json` has { usage { outputTokens, elapsedMs }, inference { provider, requestedModel, resolvedModel } }.
    static func gooseReplies(_ db: OpaquePointer?, _ cutoff: Double, _ st: inout FileState) -> [LogTool.Reply]? {
        // Rows are replaced and their metadata filled in later, so read the whole window; ids sort out repeats.
        // Older versions store seconds, newer ones may store ms.
        var replies: [LogTool.Reply] = []
        let ok = query(db, """
            SELECT coalesce(message_id, session_id || ':' || created_timestamp), created_timestamp,
                   json_extract(metadata_json, '$.usage.outputTokens'), json_extract(metadata_json, '$.usage.elapsedMs'),
                   coalesce(json_extract(metadata_json, '$.inference.resolvedModel'), json_extract(metadata_json, '$.inference.requestedModel')),
                   json_extract(metadata_json, '$.inference.provider')
            FROM messages WHERE role = 'assistant' AND created_timestamp >= ? AND json_valid(metadata_json)
              AND json_extract(metadata_json, '$.usage.elapsedMs') > 0
            """, bind: Int64(cutoff)) { row in
            guard let id = text(row, 0), let model = text(row, 4) else { return }
            let created = sqlite3_column_double(row, 1)
            replies.append((Sample(source: .goose, model: label(model, text(row, 5), own: "goose"),
                                   end: created > 1e11 ? created / 1000 : created, duration: sqlite3_column_double(row, 3) / 1000,
                                   tokens: Int(sqlite3_column_int64(row, 2))), "goose:\(id)"))
        }
        return ok ? replies : nil
    }

    /// Devin: `message_nodes.chat_message` has metadata { request_id, generation_model, metrics { output_tokens, total_time_ms } }.
    /// A row is written once its reply is complete.
    static func devinReplies(_ db: OpaquePointer?, _ cutoff: Double, _ st: inout FileState) -> [LogTool.Reply]? {
        var replies: [LogTool.Reply] = []
        var newest = st.openCodeUpdated ?? 0
        let ok = query(db, """
            SELECT m.row_id, m.created_at, json_extract(m.chat_message, '$.metadata.metrics.output_tokens'),
                   json_extract(m.chat_message, '$.metadata.metrics.total_time_ms'),
                   coalesce(json_extract(m.chat_message, '$.metadata.generation_model'), s.model),
                   coalesce(json_extract(m.chat_message, '$.metadata.request_id'), m.session_id || ':' || m.node_id)
            FROM message_nodes m JOIN sessions s ON s.id = m.session_id
            WHERE m.row_id > ? AND json_valid(m.chat_message) ORDER BY m.row_id
            """, bind: newest) { row in
            newest = sqlite3_column_int64(row, 0)
            guard let model = text(row, 4), let id = text(row, 5), sqlite3_column_double(row, 3) > 0 else { return }
            replies.append((Sample(source: .devin, model: model, end: sqlite3_column_double(row, 1), duration: sqlite3_column_double(row, 3) / 1000,
                                   tokens: Int(sqlite3_column_int64(row, 2))), "devin:\(id)"))
        }
        if ok { st.openCodeUpdated = newest }
        return ok ? replies : nil
    }

    private static func text(_ row: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(row, column).map { String(cString: $0) }
    }
}
