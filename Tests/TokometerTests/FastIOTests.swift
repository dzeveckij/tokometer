import XCTest
import SQLite3
@testable import Tokometer

final class FastIOTests: XCTestCase {
    func testParseISOMatchesTimegmAcrossDates() {
        let cases = [
            "1970-01-01T00:00:00Z",
            "2000-02-29T12:34:56.789Z",
            "2024-02-29T23:59:59.999999Z",
            "2024-03-01T00:00:00.001Z",
            "2025-12-31T23:59:59.5Z",
            "2026-01-01T00:00:00Z",
            "2026-10-09T06:59:47.669Z",
            "2026-12-11T08:55:26.123456Z",
        ]
        for iso in cases {
            let fast = parseISO(iso)
            let ref = referenceTimegmISO(iso)
            XCTAssertNotNil(fast, iso)
            XCTAssertEqual(fast!, ref!, accuracy: 1e-6, iso)
        }
        XCTAssertNil(parseISO("not-a-timestamp"))
        XCTAssertNil(parseISO("2026-10-09 06:59:47Z"))
        XCTAssertNil(parseISO("abcd-ef-ghTij:kl:mnZ"))
        XCTAssertNil(parseISO("2026-13-01T00:00:00Z"))
        XCTAssertNil(parseISO("2026-01-01T25:00:00Z"))
    }

    func testParseJSONIntOverflowReturnsNil() {
        let huge = "99999999999999999999999999999"
        let res = huge.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            parseJSONInt(UnsafeRawBufferPointer(buf))
        }.flatMap { $0 }
        XCTAssertNil(res)
        let ok = "123456"
        let resOK = ok.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            parseJSONInt(UnsafeRawBufferPointer(buf))
        }.flatMap { $0 }
        XCTAssertEqual(resOK, 123456)
    }

    func testParseJSONDoubleHandlesDecimalsAndRejectsScientific() {
        func parse(_ s: String) -> Double? {
            s.utf8.withContiguousStorageIfAvailable { buf -> Double? in
                parseJSONDouble(UnsafeRawBufferPointer(buf))
            }.flatMap { $0 }
        }
        XCTAssertEqual(parse("1765432100123") ?? 0, 1765432100123, accuracy: 1e-6)
        XCTAssertEqual(parse("1234.567") ?? 0, 1234.567, accuracy: 1e-6)
        XCTAssertNil(parse("1.5e6"))
        XCTAssertNil(parse("-42"))
        XCTAssertNil(parse("12."))
        // Bit-identical to the correctly rounded value JSONSerialization/strtod produce.
        for s in ["0.3", "0.1", "1234.567", "8812.3", "1765432100123.45", "99.999", "0.000001", "123456789012345"] {
            XCTAssertEqual(parse(s), Double(s), s)
        }
        XCTAssertNil(parse("1234567890123456"))   // more than 15 digits: exact parse not guaranteed
    }

    func testFastWalkFilesIgnoresSymlinkDirectoryLoops() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walk-loop-\(UUID().uuidString)")
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try "hi\n".write(to: sub.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: sub.appendingPathComponent("loop").path, withDestinationPath: dir.path)

        var found: [String] = []
        fastWalkFiles(root: dir.path, matchName: { $0.hasSuffix(".jsonl") }) { file in
            found.append(file.name)
        }
        XCTAssertEqual(found, ["a.jsonl"])
    }

    func testDirtyScanFiltersAntigravityDirsAndResolvesWalSidecar() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dirty-agy-\(UUID().uuidString)")
        let validConv = dir.appendingPathComponent("antigravity-insiders/conversations")
        let bogusConv = dir.appendingPathComponent("tmp/conversations")
        try FileManager.default.createDirectory(at: validConv, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bogusConv, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeDB(at path: String, model: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, """
                CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB);
                CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
                """, nil, nil, nil), SQLITE_OK)
            let nowSec = UInt64(Date().timeIntervalSince1970)
            func varint(_ v: UInt64) -> [UInt8] {
                var n = v, out: [UInt8] = []
                repeat { var b = UInt8(n & 0x7F); n >>= 7; if n != 0 { b |= 0x80 }; out.append(b) } while n != 0
                return out
            }
            func fv(_ f: UInt64, _ v: UInt64) -> [UInt8] { varint((f << 3) | 0) + varint(v) }
            func fb(_ f: UInt64, _ b: [UInt8]) -> [UInt8] { varint((f << 3) | 2) + varint(UInt64(b.count)) + b }
            func fs(_ f: UInt64, _ s: String) -> [UInt8] { fb(f, Array(s.utf8)) }
            func ts(_ sec: UInt64) -> [UInt8] { fv(1, sec) }
            let gen = fb(1, fs(19, model))
            let meta = fb(1, ts(nowSec - 5)) + fb(7, ts(nowSec - 1)) + fb(9, fv(3, 400)) + fb(20, fv(3, 0))
            func ins(_ sql: String, _ idx: Int64, _ extra: Int64?, _ b: [UInt8]) {
                var stmt: OpaquePointer?
                XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
                sqlite3_bind_int64(stmt, 1, idx)
                var c: Int32 = 2
                if let extra { sqlite3_bind_int64(stmt, c, extra); c += 1 }
                _ = b.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, c, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
                sqlite3_finalize(stmt)
            }
            ins("INSERT INTO gen_metadata VALUES (?, ?)", 0, nil, gen)
            ins("INSERT INTO steps VALUES (?, ?, ?)", 1, 15, meta)
        }

        let validDB = validConv.appendingPathComponent("real.db").path
        let bogusDB = bogusConv.appendingPathComponent("bogus.db").path
        try makeDB(at: validDB, model: "gemini-4-neon")
        try makeDB(at: bogusDB, model: "should-not-match")

        let scanner = Tokometer.Scanner()
        scanner.antigravityRoots = (dir, dir.appendingPathComponent("empty-t3"))
        // Pass -wal path (and resolved symlink path) to verify sidecar stripping + symlink remapping + non-antigravity rejection.
        let resolvedValidWal = URL(fileURLWithPath: validDB + "-wal").resolvingSymlinksInPath().path
        let resolvedBogusDB = URL(fileURLWithPath: bogusDB).resolvingSymlinksInPath().path
        let samples = scanner.scan(dirtyPaths: [resolvedValidWal, resolvedBogusDB])
        XCTAssertEqual(samples.map(\.model), ["gemini-4-neon"])
    }

    // MARK: Claude/Codex scanning against a temporary home

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func isoString(_ t: Double) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// One Codex response (500 tokens over 10 s) with no response_id, so nothing dedupes a re-read.
    private func codexSession(_ now: Double) -> String {
        [
            #"{"timestamp":"\#(isoString(now - 60))","type":"turn_context","payload":{"model":"gpt-test"}}"#,
            #"{"timestamp":"\#(isoString(now - 60))","type":"event_msg","payload":{"type":"task_started"}}"#,
            #"{"timestamp":"\#(isoString(now - 50))","type":"token_usage_record","payload":{"usage":{"output_tokens":500}}}"#,
        ].joined(separator: "\n") + "\n"
    }

    private func codexDatePath(_ t: Double) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: t))
        return String(format: "%04d/%02d/%02d", c.year ?? 0, c.month ?? 1, c.day ?? 1)
    }

    func testFullScanReadsCodexSessionOnceWhenInBothDirs() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date().timeIntervalSince1970
        let live = home.appendingPathComponent(".codex/sessions/\(codexDatePath(now))")
        let archived = home.appendingPathComponent(".codex/archived_sessions")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        try codexSession(now).write(to: live.appendingPathComponent("rollout-a.jsonl"), atomically: true, encoding: .utf8)
        try codexSession(now).write(to: archived.appendingPathComponent("rollout-a.jsonl"), atomically: true, encoding: .utf8)

        let scanner = Tokometer.Scanner()
        scanner.home = home
        let samples = scanner.scan()
        XCTAssertEqual(samples.filter { $0.source == .codex }.count, 1)
        XCTAssertEqual(samples.first?.tokens, 500)
    }

    func testDirtyScanKeepsCodexStateWhenSessionIsArchived() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date().timeIntervalSince1970
        let live = home.appendingPathComponent(".codex/sessions/\(codexDatePath(now))")
        let archived = home.appendingPathComponent(".codex/archived_sessions")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        let old = live.appendingPathComponent("rollout-b.jsonl")
        try codexSession(now).write(to: old, atomically: true, encoding: .utf8)

        let scanner = Tokometer.Scanner()
        scanner.home = home
        XCTAssertEqual(scanner.scan().count, 1)
        let offset = scanner.cache.files["codex/rollout-b.jsonl"]?.offset
        XCTAssertNotNil(offset)

        let new = archived.appendingPathComponent("rollout-b.jsonl")
        try FileManager.default.moveItem(at: old, to: new)
        // FSEvents reports both the vanished path and the new one; whichever comes first, state survives.
        XCTAssertEqual(scanner.scan(dirtyPaths: [old.path, new.path]).count, 0)
        XCTAssertEqual(scanner.cache.files["codex/rollout-b.jsonl"]?.offset, offset)
        XCTAssertEqual(scanner.scan().count, 0)   // the next full sweep doesn't count it again
    }

    func testCodexShouldDescendPrunesOldDatesAndHandlesBoundaries() {
        let root = "/tmp/.codex/sessions"

        // Year boundary: cutoff 2026-01-01T12:00:00Z with 7-day buffer -> minDate = (2025, 12, 25)
        let jan1 = Date(timeIntervalSince1970: parseISO("2026-01-01T12:00:00Z")!)
        let yearBoundaryMin = Tokometer.Scanner.codexMinDate(cutoff: jan1, bufferDays: 7)
        XCTAssertEqual(yearBoundaryMin.year, 2025)
        XCTAssertEqual(yearBoundaryMin.month, 12)
        XCTAssertEqual(yearBoundaryMin.day, 25)

        // Depth 0: YYYY
        XCTAssertFalse(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2024", dirName: "2024", depth: 0, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025", dirName: "2025", depth: 0, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026", dirName: "2026", depth: 0, minDate: yearBoundaryMin))

        // Depth 1: YYYY/MM across year boundary
        XCTAssertFalse(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/11", dirName: "11", depth: 1, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/12", dirName: "12", depth: 1, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/01", dirName: "01", depth: 1, minDate: yearBoundaryMin))

        // Depth 2: YYYY/MM/DD across year boundary
        XCTAssertFalse(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/12/24", dirName: "24", depth: 2, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/12/25", dirName: "25", depth: 2, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/12/31", dirName: "31", depth: 2, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/01/01", dirName: "01", depth: 2, minDate: yearBoundaryMin))

        // Month boundary: cutoff 2026-03-02T00:00:00Z with 3-day buffer -> minDate = (2026, 2, 27)
        let mar2 = Date(timeIntervalSince1970: parseISO("2026-03-02T00:00:00Z")!)
        let monthBoundaryMin = Tokometer.Scanner.codexMinDate(cutoff: mar2, bufferDays: 3)
        XCTAssertEqual(monthBoundaryMin.year, 2026)
        XCTAssertEqual(monthBoundaryMin.month, 2)
        XCTAssertEqual(monthBoundaryMin.day, 27)
        XCTAssertFalse(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/01", dirName: "01", depth: 1, minDate: monthBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/02", dirName: "02", depth: 1, minDate: monthBoundaryMin))
        XCTAssertFalse(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/02/26", dirName: "26", depth: 2, minDate: monthBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/02/28", dirName: "28", depth: 2, minDate: monthBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2026/03/01", dirName: "01", depth: 2, minDate: monthBoundaryMin))

        // Non-numeric, malformed, and deeper custom directories are never dropped
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/custom", dirName: "custom", depth: 0, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/custom/01", dirName: "01", depth: 1, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/custom/01/01", dirName: "01", depth: 2, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/notes", dirName: "notes", depth: 1, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/12/extra", dirName: "extra", depth: 2, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/13", dirName: "13", depth: 1, minDate: yearBoundaryMin))
        XCTAssertTrue(Tokometer.Scanner.shouldDescendCodexDir(path: "\(root)/2025/12/31/nested", dirName: "nested", depth: 3, minDate: yearBoundaryMin))
    }

    func testFastWalkFilesPrunesCodexDateDirectories() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("walk-prune-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = [
            "2024/12/31/old-year.jsonl",
            "2025/11/30/old-month.jsonl",
            "2025/12/24/old-day.jsonl",
            "2025/12/25/min-day.jsonl",
            "2025/12/31/year-end.jsonl",
            "2026/01/01/new-year.jsonl",
            "custom/01/01/custom.jsonl",
        ]
        for rel in paths {
            let fileURL = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "{}\n".write(to: fileURL, atomically: true, encoding: .utf8)
        }

        let minDate = (year: 2025, month: 12, day: 25)
        var visitedDirs: [String] = []
        var found: [String] = []
        fastWalkFiles(
            root: dir.path,
            shouldDescend: { path, dirName, depth in
                let keep = Tokometer.Scanner.shouldDescendCodexDir(path: path, dirName: dirName, depth: depth, minDate: minDate)
                if keep { visitedDirs.append(dirName) }
                return keep
            },
            matchName: { $0.hasSuffix(".jsonl") }
        ) { file in
            found.append(file.name)
        }

        XCTAssertEqual(Set(found), ["min-day.jsonl", "year-end.jsonl", "new-year.jsonl", "custom.jsonl"])
        XCTAssertFalse(visitedDirs.contains("2024"))
        XCTAssertFalse(visitedDirs.contains("11"))
        XCTAssertFalse(visitedDirs.contains("24"))
    }

    func testFullScanSkipsExpiredCodexDateFolders() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date().timeIntervalSince1970

        let expired = home.appendingPathComponent(".codex/sessions/2020/01/01")
        let recent = home.appendingPathComponent(".codex/sessions/\(codexDatePath(now))")
        try FileManager.default.createDirectory(at: expired, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recent, withIntermediateDirectories: true)

        // Even with a fresh mtime and recent timestamps inside, an expired date folder is pruned by default lookback.
        try codexSession(now).write(to: expired.appendingPathComponent("rollout-expired.jsonl"), atomically: true, encoding: .utf8)
        try codexSession(now).write(to: recent.appendingPathComponent("rollout-recent.jsonl"), atomically: true, encoding: .utf8)

        let scanner = Tokometer.Scanner()
        scanner.home = home
        let samples = scanner.scan()
        XCTAssertEqual(samples.filter { $0.source == .codex }.count, 1)
        XCTAssertNotNil(scanner.cache.files["codex/rollout-recent.jsonl"])
        XCTAssertNil(scanner.cache.files["codex/rollout-expired.jsonl"])
    }

    func testDirtyScanIgnoresHiddenPathsLikeFullScan() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let hidden = home.appendingPathComponent(".claude/projects/.trash")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        let file = hidden.appendingPathComponent("s.jsonl")
        try "{}\n".write(to: file, atomically: true, encoding: .utf8)

        let scanner = Tokometer.Scanner()
        scanner.home = home
        _ = scanner.scan(dirtyPaths: [file.path])
        XCTAssertNil(scanner.cache.files[file.path])
        _ = scanner.scan()
        XCTAssertNil(scanner.cache.files[file.path])
    }

    func testClaudeIncrementalReadsMatchOneShotRead() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".claude/projects/p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date().timeIntervalSince1970 - 600
        var lines: [String] = []
        var parent = "null"
        for turn in 0..<40 {
            let t0 = now + Double(turn) * 10
            let u = "u\(turn)", a = "a\(turn)", x = "x\(turn)"
            lines.append(#"{"type":"user","timestamp":"\#(isoString(t0))","uuid":"\#(u)","parentUuid":\#(parent),"message":{"role":"user","content":"hi \"there\""}}"#)
            lines.append(#"{"type":"attachment","timestamp":"\#(isoString(t0 + 1))","uuid":"\#(x)","parentUuid":"\#(u)"}"#)
            lines.append(#"{"type":"assistant","timestamp":"\#(isoString(t0 + 6))","uuid":"\#(a)","parentUuid":"\#(x)","message":{"id":"m\#(turn)","model":"claude-test","usage":{"output_tokens":\#(300 + turn),"speed":"fast"}},"toolUseResult":{"big":"\#(String(repeating: "z", count: 5000))"}}"#)
            parent = "\"\(a)\""
        }
        let file = dir.appendingPathComponent("s.jsonl")

        func run(chunks: Int) throws -> [Sample] {
            try? FileManager.default.removeItem(at: file)
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let scanner = Tokometer.Scanner()
            scanner.home = home
            var out: [Sample] = []
            let per = (lines.count + chunks - 1) / chunks
            for c in 0..<chunks {
                let part = lines[min(lines.count, c * per)..<min(lines.count, (c + 1) * per)]
                let h = try FileHandle(forWritingTo: file)
                h.seekToEndOfFile()
                h.write(part.map { $0 + "\n" }.joined().data(using: .utf8)!)
                try h.close()
                out += scanner.scan()
                // Compact recentTs the way save() does (save() itself would write the real cache.json).
                for key in scanner.cache.files.keys {
                    Tokometer.Scanner.pruneRecentTs(&scanner.cache.files[key]!.recentTs, keep: 64)
                }
            }
            return out.sorted { $0.end < $1.end }
        }
        let oneShot = try run(chunks: 1)
        let incremental = try run(chunks: 37)
        XCTAssertEqual(oneShot.count, 40)
        XCTAssertEqual(oneShot.map(\.end), incremental.map(\.end))
        XCTAssertEqual(oneShot.map(\.duration), incremental.map(\.duration))
        XCTAssertEqual(oneShot.map(\.tokens), incremental.map(\.tokens))
        XCTAssertEqual(oneShot.first?.tier, "fast")
        // Start is the prompt (through the attachment's inherited time), not the attachment itself.
        XCTAssertEqual(oneShot.first?.duration ?? 0, 6, accuracy: 0.01)
    }

    private func referenceTimegmISO(_ s: String) -> Double? {
        let u = Array(s.utf8)
        guard u.count >= 20, u[4] == 45, u[10] == 84 else { return nil }
        func n(_ a: Int, _ b: Int) -> Int32 {
            var v: Int32 = 0
            for i in a..<b { v = v * 10 + Int32(u[i] &- 48) }
            return v
        }
        var t = tm()
        t.tm_year = n(0, 4) - 1900; t.tm_mon = n(5, 7) - 1; t.tm_mday = n(8, 10)
        t.tm_hour = n(11, 13); t.tm_min = n(14, 16); t.tm_sec = n(17, 19)
        var frac = 0.0
        if u[19] == 46 {
            var i = 20, scale = 0.1
            while i < u.count, u[i] >= 48, u[i] <= 57 { frac += Double(u[i] - 48) * scale; scale /= 10; i += 1 }
        }
        return Double(timegm(&t)) + frac
    }

    func testHistoryDayMatchesCalendar() {
        let base = Date().timeIntervalSince1970
        for offsetDays in stride(from: -40, through: 5, by: 3) {
            let t = base + Double(offsetDays) * 86400
            let c = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: t))
            let expected = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            XCTAssertEqual(History.day(t), expected)
        }
    }

    func testJSONObjectScannerHandlesNestedQuotesAndEscapes() {
        // Contains escaped quotes, nested objects with decoy keys ("type", "timestamp"), and arbitrary order.
        let line = #"{"toolUseResult":{"nested":"hello \"type\":\"assistant\" \\\" }","timestamp":"1999-01-01T00:00:00Z"},"parentUuid":null,"type":"user","uuid":"u-1","timestamp":"2026-12-11T08:00:00.250Z"}"#
        var seenKeys: [String: String] = [:]
        let ok = line.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let raw = UnsafeRawBufferPointer(buf)
            return scanJSONObject(raw) { k, v in
                seenKeys[stringFromBytes(k)] = stringFromBytes(v)
            }
        }
        XCTAssertEqual(ok, true)
        XCTAssertEqual(seenKeys["type"], "\"user\"")
        XCTAssertEqual(seenKeys["uuid"], "\"u-1\"")
        XCTAssertEqual(seenKeys["parentUuid"], "null")
        XCTAssertEqual(seenKeys["timestamp"], "\"2026-12-11T08:00:00.250Z\"")
    }

    func testForEachLineHandlesLinesLargerThanInitialBufferAndAppends() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("big.jsonl")
        let huge = String(repeating: "x", count: 1_500_000) // > 1 MB initial buffer
        let content = "{\"a\":1}\n{\"big\":\"\(huge)\"}\n{\"b\":2}" // trailing partial line without newline
        try content.write(to: file, atomically: true, encoding: .utf8)

        var lengths: [Int] = []
        let off1 = forEachLine(path: file.path, from: 0) { line in lengths.append(line.count) }
        XCTAssertEqual(lengths, [7, 1_500_010])

        // Append newline + another line
        let fh = try FileHandle(forWritingTo: file)
        fh.seekToEndOfFile()
        fh.write(Data("\n{\"c\":3}\n".utf8))
        try fh.close()

        var more: [String] = []
        let off2 = forEachLine(path: file.path, from: off1) { line in more.append(stringFromBytes(line)) }
        XCTAssertEqual(more, ["{\"b\":2}", "{\"c\":3}"])
        XCTAssertGreaterThan(off2, off1)
    }

    func testPruneRecentTsKeepsNewestEntries() {
        var map: [String: Double] = [:]
        for i in 0..<200 { map["u\(i)"] = Double(i) }
        Tokometer.Scanner.pruneRecentTs(&map, keep: 32)
        XCTAssertEqual(map.count, 32)
        XCTAssertEqual(map["u199"], 199)
        XCTAssertEqual(map["u168"], 168)
        XCTAssertNil(map["u167"])
    }

    func testAntigravityZeroAllocProtobufAndEarlyBailout() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-pb-\(UUID().uuidString)")
        let conv = dir.appendingPathComponent("antigravity/conversations")
        try FileManager.default.createDirectory(at: conv, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = conv.appendingPathComponent("c1.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            """, nil, nil, nil), SQLITE_OK)

        let nowSec = UInt64(Date().timeIntervalSince1970)
        // Encode protobuf helpers
        func varint(_ v: UInt64) -> [UInt8] {
            var n = v, out: [UInt8] = []
            repeat {
                var b = UInt8(n & 0x7F); n >>= 7
                if n != 0 { b |= 0x80 }
                out.append(b)
            } while n != 0
            return out
        }
        func fieldVarint(_ f: UInt64, _ v: UInt64) -> [UInt8] { varint((f << 3) | 0) + varint(v) }
        func fieldBytes(_ f: UInt64, _ b: [UInt8]) -> [UInt8] { varint((f << 3) | 2) + varint(UInt64(b.count)) + b }
        func fieldStr(_ f: UInt64, _ s: String) -> [UInt8] { fieldBytes(f, Array(s.utf8)) }
        func ts(_ sec: UInt64, _ nanos: UInt64 = 0) -> [UInt8] { fieldVarint(1, sec) + fieldVarint(2, nanos) }

        let genBlob = fieldBytes(1, fieldBytes(4, fieldStr(11, "resp-1")) + fieldStr(19, "gemini-4-neon"))
            + fieldBytes(3, fieldVarint(1, 42) + fieldStr(28, "gemini-4-neon-high"))
        let stepMeta = fieldBytes(1, ts(nowSec - 10))
            + fieldBytes(7, ts(nowSec - 5))
            + fieldBytes(9, fieldVarint(1, 42) + fieldVarint(3, 500) + fieldStr(11, "resp-1"))
            + fieldBytes(20, fieldVarint(3, 0))

        func insertBlob(_ sql: String, idx: Int64, extra: Int64?, blob: [UInt8]) {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
            sqlite3_bind_int64(stmt, 1, idx)
            var col: Int32 = 2
            if let extra { sqlite3_bind_int64(stmt, col, extra); col += 1 }
            blob.withUnsafeBytes { raw in
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                sqlite3_bind_blob(stmt, col, raw.baseAddress, Int32(raw.count), transient)
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }

        insertBlob("INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", idx: 0, extra: nil, blob: genBlob)
        insertBlob("INSERT INTO steps (idx, step_type, metadata) VALUES (?, ?, ?)", idx: 1, extra: 15, blob: stepMeta)

        let scanner = Tokometer.Scanner()
        scanner.antigravityRoots = (dir, dir.appendingPathComponent("empty-t3"))
        var out: [Sample] = []
        scanner.scanAntigravity(cutoff: Date().addingTimeInterval(-scanner.lookback), &out)

        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].model, "gemini-4-neon")
        XCTAssertEqual(out[0].requested, "gemini-4-neon-high")
        XCTAssertEqual(out[0].tokens, 500)
        XCTAssertEqual(out[0].duration, 5.0, accuracy: 0.001)
        XCTAssertEqual(out[0].tps, 100.0, accuracy: 0.001)

        // Second scan on unchanged DB returns nothing
        var out2: [Sample] = []
        scanner.scanAntigravity(cutoff: Date().addingTimeInterval(-scanner.lookback), &out2)
        XCTAssertTrue(out2.isEmpty)
    }
}
