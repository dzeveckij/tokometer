import Darwin
import Foundation
import SQLite3

/// OpenCode keeps sessions under $XDG_DATA_HOME/opencode (default ~/.local/share/opencode):
///   - v2: opencode.db, table `session_message` (type = 'assistant', JSON `data`)
///   - v1 SQLite: opencode.db, table `message` (JSON `data` with role = 'assistant')
///   - older: storage/message/<session>/<message>.json
/// An assistant message is one model response:
///   time { created (request sent), streamed (stream ended), completed (after its tool calls ran) } in ms,
///   tokens { output (text + tool calls), reasoning }, model { id, providerID, variant }
///   (older: modelID / providerID at the top level).
/// Kilo Code and MiMo Code are forks that kept the v1 SQLite layout. They have no `streamed`, and
/// `completed` counts tool time, so the end comes from the message's parts (table `part`): the last
/// text to finish or tool to start.
extension Scanner {
    func xdgDataDir() -> URL {
        ProcessInfo.processInfo.environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".local/share")
    }

    /// OpenCode and its forks: data directory and what database names start with.
    func openCodeFamily() -> [(source: Source, dir: URL, prefix: String)] {
        [(.opencode, openCodeDir ?? xdgDataDir().appendingPathComponent("opencode"), "opencode"),
         (.kilo, xdgDataDir().appendingPathComponent("kilo"), "kilo"),
         (.mimo, xdgDataDir().appendingPathComponent("mimocode"), "mimocode")]
    }

    func scanOpenCode(cutoff: Date, seenKeys: inout Set<String>?, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970

        // SQLite (v1.2+ and v2). Channel builds use opencode-<channel>.db.
        for (source, dir, prefix) in openCodeFamily() {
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
                if name.hasPrefix(prefix) && name.hasSuffix(".db") {
                    dbNames.append(name)
                } else if name.hasPrefix(prefix) && name.hasSuffix(".db-wal") {
                    walNames.insert(name)
                }
            }
            for name in dbNames {
                let path = dirPath + "/" + name
                var stamp = fastMtime(path) ?? 0
                let walName = name + "-wal"
                if walNames.contains(walName), let wm = fastMtime(dirPath + "/" + walName), wm > stamp {
                    stamp = wm
                }
                note(source, changed: stamp)
                if stamp < cutoffUnix { cache.files[path] = nil; continue }
                seenKeys?.insert(path)
                var st = cache.files[path] ?? FileState()
                if st.stamp == stamp { continue }
                let ok = readOpenCodeDB(path: path, source: source, now: now, &st, &out)
                if ok { st.stamp = stamp }
                noteQuery(source, path: path, ok: ok)
                cache.files[path] = st
            }
        }

        // Older JSON storage: one file per message.
        let messagesPath = openCodeFamily()[0].dir.appendingPathComponent("storage/message").path
        fastWalkFiles(root: messagesPath, matchName: { $0.hasSuffix(".json") }) { file in
            let key = file.path
            note(.opencode, changed: file.mtime, path: key)
            if file.mtime < cutoffUnix { cache.files[key] = nil; return }
            seenKeys?.insert(key)
            if cache.files[key]?.size == file.size, cache.files[key]?.stamp == file.mtime { return }
            scanOpenCodeJSONFile(path: key, size: file.size, mtime: file.mtime, now: now, &out)
        }
    }

    func scanOpenCode(cutoff: Date, _ out: inout [Sample]) {
        var ignored: Set<String>? = nil
        scanOpenCode(cutoff: cutoff, seenKeys: &ignored, now: Date().timeIntervalSince1970, &out)
    }

    func scanOpenCodePaths(dbPaths: [String: Source], jsonPaths: Set<String>, cutoff: Date, now: Double, _ out: inout [Sample]) {
        let cutoffUnix = cutoff.timeIntervalSince1970
        for (path, source) in dbPaths.sorted(by: { $0.key < $1.key }) {
            var stamp = fastMtime(path) ?? 0
            if let wm = fastMtime(path + "-wal"), wm > stamp { stamp = wm }
            if stamp == 0 || stamp < cutoffUnix { cache.files[path] = nil; continue }
            var st = cache.files[path] ?? FileState()
            if st.stamp == stamp { continue }
            if readOpenCodeDB(path: path, source: source, now: now, &st, &out) { st.stamp = stamp }
            cache.files[path] = st
        }
        for path in jsonPaths.sorted() {
            guard let info = fastStat(path) else { cache.files[path] = nil; continue }
            if info.mtime < cutoffUnix { cache.files[path] = nil; continue }
            if cache.files[path]?.size == info.size, cache.files[path]?.stamp == info.mtime { continue }
            scanOpenCodeJSONFile(path: path, size: info.size, mtime: info.mtime, now: now, &out)
        }
    }

    private func scanOpenCodeJSONFile(path: String, size: UInt64, mtime: Double, now: Double, _ out: inout [Sample]) {
        autoreleasepool {
            var st = FileState()
            st.size = size
            let url = URL(fileURLWithPath: path)
            if let data = try? Data(contentsOf: url),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["role"] as? String == "assistant" {
                let id = obj["id"] as? String ?? url.deletingPathExtension().lastPathComponent
                if let s = Scanner.openCodeSample(obj) {
                    add(s, id: "opencode:" + id, now: now, &out)
                    st.stamp = mtime
                }
                // Not finished yet: leave stamp unset so the file is read again when it changes.
            } else {
                st.stamp = mtime   // not an assistant message; skip until it changes
            }
            cache.files[path] = st
        }
    }

    /// Reads assistant messages updated since the last read. Returns false if the DB couldn't be
    /// read (retried next scan).
    private func readOpenCodeDB(path: String, source: Source, now: Double, _ st: inout FileState, _ out: inout [Sample]) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2("file:\(path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        else { sqlite3_close(db); return false }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        var tables = Set<String>()
        guard Scanner.query(db, "SELECT name FROM sqlite_master WHERE type = 'table'", { stmt in
            if let c = sqlite3_column_text(stmt, 0) { tables.insert(String(cString: c)) }
        }) else { return false }

        let sql: String
        if source != .opencode, tables.isSuperset(of: ["message", "part"]) {
            // Newer Kilo versions have an unused `session_message` too.
            sql = """
                SELECT id, time_updated, data,
                       (SELECT max(coalesce(json_extract(p.data, '$.state.time.start'), json_extract(p.data, '$.time.end')))
                        FROM part p WHERE p.message_id = m.id AND json_valid(p.data))
                FROM message m WHERE time_updated > ? ORDER BY time_updated
                """
        } else if tables.contains("session_message") {
            sql = "SELECT id, time_updated, data, 0 FROM session_message WHERE type = 'assistant' AND time_updated > ? ORDER BY time_updated"
        } else if tables.contains("message") {
            sql = "SELECT id, time_updated, data, 0 FROM message WHERE time_updated > ? ORDER BY time_updated"
        } else {
            return true   // not an OpenCode sessions database
        }

        // Messages are rewritten while streaming and their time_updated moves forward when they
        // finish, so reading everything updated after the newest row seen picks each up once done.
        var newest = st.openCodeUpdated ?? 0
        let ok = Scanner.query(db, sql, bind: newest) { stmt in
            autoreleasepool {
                newest = max(newest, sqlite3_column_int64(stmt, 1))
                guard let idC = sqlite3_column_text(stmt, 0), let raw = sqlite3_column_blob(stmt, 2) else { return }
                let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: raw), count: Int(sqlite3_column_bytes(stmt, 2)), deallocator: .none)
                guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      (obj["role"] as? String ?? "assistant") == "assistant",
                      let s = Scanner.openCodeSample(obj, source: source, generated: sqlite3_column_double(stmt, 3)) else { return }
                add(s, id: "\(source.rawValue):" + String(cString: idC), now: now, &out)
            }
        }
        if ok { st.openCodeUpdated = newest }
        return ok
    }

    /// A finished OpenCode assistant message as a sample; nil while streaming or if it failed.
    /// `generated` is when its last part was, if known.
    static func openCodeSample(_ m: [String: Any], source: Source = .opencode, generated partsEnd: Double = 0) -> Sample? {
        guard let time = m["time"] as? [String: Any],
              var created = (time["created"] as? NSNumber)?.doubleValue,
              var end = ((time["streamed"] ?? time["completed"]) as? NSNumber)?.doubleValue,
              let tokens = m["tokens"] as? [String: Any] else { return nil }
        if partsEnd > created { end = min(end, partsEnd) }
        if created < 1e11 { created *= 1000; end *= 1000 }   // some MiMo Code versions write seconds
        // `output` is the visible text and tool calls; reasoning is counted separately. Claude Code
        // and Codex both include thinking in their output, so add it here too.
        let generated = ((tokens["output"] as? NSNumber)?.intValue ?? 0)
            + ((tokens["reasoning"] as? NSNumber)?.intValue ?? 0)

        let model = m["model"] as? [String: Any]
        guard let id = model?["id"] as? String ?? m["modelID"] as? String else { return nil }
        let provider = model?["providerID"] as? String ?? m["providerID"] as? String
        let variant = model?["variant"] as? String ?? m["variant"] as? String

        // OpenCode's own models are shown by name; the same model through another provider
        // (e.g. openrouter) can be much faster or slower, so keep the provider in the label.
        let name = provider == nil || provider == source.rawValue ? id : "\(provider!)/\(id)"
        return Sample(source: source, model: name, end: end / 1000, duration: (end - created) / 1000,
                      tokens: generated, tier: variant == "default" ? nil : variant)
    }

    static func query(_ db: OpaquePointer?, _ sql: String, bind: Int64? = nil, _ row: (OpaquePointer?) -> Void) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        if let bind { sqlite3_bind_int64(stmt, 1, bind) }
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { row(stmt); rc = sqlite3_step(stmt) }
        return rc == SQLITE_DONE
    }
}
