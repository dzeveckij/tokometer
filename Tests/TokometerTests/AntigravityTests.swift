import XCTest
import SQLite3
@testable import Tokometer

final class AntigravityTests: XCTestCase {
    private var root: URL!
    private var baseMtime: Double = 0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString)")
        baseMtime = Date().timeIntervalSince1970 - 600
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
    }

    private func scanner() -> Tokometer.Scanner {
        let s = Tokometer.Scanner()
        s.antigravityRoots = (root.appendingPathComponent("gemini"), root.appendingPathComponent("t3"))
        return s
    }

    private func scan(_ s: Tokometer.Scanner) -> [Sample] {
        var out: [Sample] = []
        s.scanAntigravity(cutoff: Date().addingTimeInterval(-s.lookback), &out)
        return out
    }

    // MARK: Protobuf & SQLite test helpers

    private func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    private func fieldVarint(_ field: Int, _ value: UInt64) -> [UInt8] {
        varint(UInt64(field << 3)) + varint(value)
    }

    private func fieldBytes(_ field: Int, _ bytes: [UInt8]) -> [UInt8] {
        varint(UInt64((field << 3) | 2)) + varint(UInt64(bytes.count)) + bytes
    }

    private func fieldString(_ field: Int, _ string: String) -> [UInt8] {
        fieldBytes(field, Array(string.utf8))
    }

    private func timestampPB(_ unix: Double) -> [UInt8] {
        let sec = UInt64(unix)
        let nanos = UInt64((unix - Double(sec)) * 1e9)
        return fieldVarint(1, sec) + fieldVarint(2, nanos)
    }

    private func stepMetadataPB(
        start: Double,
        end: Double?,
        tokens: Int,
        modelEnum: Int,
        responseId: String? = nil,
        generation: Int64? = nil,
        explicitRequested: String? = nil
    ) -> Data {
        var out = fieldBytes(1, timestampPB(start))
        if let end {
            out += fieldBytes(7, timestampPB(end))
        }
        var usage = fieldVarint(1, UInt64(modelEnum)) + fieldVarint(3, UInt64(tokens))
        if let responseId {
            usage += fieldString(11, responseId)
        }
        out += fieldBytes(9, usage)
        if let generation {
            out += fieldBytes(20, fieldVarint(3, UInt64(bitPattern: generation)))
        }
        if let explicitRequested {
            out += fieldBytes(24, fieldString(8, explicitRequested))
        }
        return Data(out)
    }

    private func genMetadataPB(
        responseId: String? = nil,
        backendModel: String? = nil,
        modelEnum: Int? = nil,
        requestedName: String? = nil
    ) -> Data {
        var out: [UInt8] = []
        if responseId != nil || backendModel != nil {
            var run: [UInt8] = []
            if let responseId {
                run += fieldBytes(4, fieldString(11, responseId))
            }
            if let backendModel {
                run += fieldString(19, backendModel)
            }
            out += fieldBytes(1, run)
        }
        if modelEnum != nil || requestedName != nil {
            var cfg: [UInt8] = []
            if let modelEnum {
                cfg += fieldVarint(1, UInt64(modelEnum))
            }
            if let requestedName {
                cfg += fieldString(28, requestedName)
            }
            out += fieldBytes(3, cfg)
        }
        return Data(out)
    }

    private func makeDB(_ name: String = "conv.db") throws -> (db: OpaquePointer?, url: URL) {
        let convDir = "gemini/antigravity/conversations"
        try mkdir(convDir)
        let url = root.appendingPathComponent(convDir).appendingPathComponent(name)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let schema = """
            CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB);
            CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
            """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        return (db, url)
    }

    private func insertStep(_ db: OpaquePointer?, idx: Int, stepType: Int = 15, metadata: Data) {
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (?, ?, ?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int64(stmt, 1, Int64(idx))
        sqlite3_bind_int64(stmt, 2, Int64(stepType))
        metadata.withUnsafeBytes { buf in
            _ = sqlite3_bind_blob(stmt, 3, buf.baseAddress, Int32(buf.count), transient)
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    private func updateStep(_ db: OpaquePointer?, idx: Int, metadata: Data) {
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "UPDATE steps SET metadata = ? WHERE idx = ?", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        metadata.withUnsafeBytes { buf in
            _ = sqlite3_bind_blob(stmt, 1, buf.baseAddress, Int32(buf.count), transient)
        }
        sqlite3_bind_int64(stmt, 2, Int64(idx))
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    private func insertGen(_ db: OpaquePointer?, idx: Int64, data: Data) {
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int64(stmt, 1, idx)
        data.withUnsafeBytes { buf in
            _ = sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(buf.count), transient)
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    private func touch(_ url: URL, tick: Int) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseMtime + Double(tick))],
            ofItemAtPath: url.path
        )
    }

    // MARK: Directory discovery

    func testFindsEveryVariantAndT3CodeDirs() throws {
        for path in ["gemini/antigravity/conversations", "gemini/antigravity-cli/conversations",
                     "gemini/antigravity-ide/conversations", "gemini/antigravity-insiders/conversations",
                     "gemini/antigravity-nobody/brain",            // no conversations dir
                     "gemini/tmp/conversations",                   // not Antigravity
                     "t3/abc123/antigravity-acp/conversations", "t3/abc123/antigravity-cli/skills"] {
            try mkdir(path)
        }
        let s = scanner()
        let found = s.antigravityConversationDirs().map { $0.path.replacingOccurrences(of: root.path + "/", with: "") }
        XCTAssertEqual(Set(found), [
            "gemini/antigravity/conversations", "gemini/antigravity-cli/conversations",
            "gemini/antigravity-ide/conversations", "gemini/antigravity-insiders/conversations",
            "t3/abc123/antigravity-acp/conversations",
        ])
    }

    func testMissingRootsAreFine() {
        let s = Tokometer.Scanner()
        s.antigravityRoots = (root.appendingPathComponent("nope"), root.appendingPathComponent("nope2"))
        XCTAssertEqual(s.antigravityConversationDirs(), [])
    }

    // MARK: Incremental gen_metadata & model name refresh

    func testMultiTurnIncrementalScanAdvancesWatermarksAndSkipsUnchangedRefresh() throws {
        let (db, url) = try makeDB()
        defer { sqlite3_close(db) }
        let now = Date().timeIntervalSince1970

        insertGen(db, idx: 0, data: genMetadataPB(responseId: "r0", backendModel: "gemini-3.8-flash", modelEnum: 10, requestedName: "gemini-3.8-flash-high"))
        insertStep(db, idx: 1, metadata: stepMetadataPB(start: now - 20, end: now - 16, tokens: 400, modelEnum: 10, responseId: "r0", generation: 0))
        try touch(url, tick: 1)

        let s = scanner()
        let turn1 = scan(s)
        XCTAssertEqual(turn1.count, 1)
        XCTAssertEqual(turn1[0].model, "gemini-3.8-flash")
        XCTAssertEqual(turn1[0].requested, "gemini-3.8-flash-high")
        XCTAssertEqual(turn1[0].tokens, 400)
        XCTAssertEqual(turn1[0].duration, 4.0, accuracy: 0.01)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastIdx, 1)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastGenIdx, 0)
        XCTAssertEqual(s.cache.files[url.path]?.agyNames?[10]?["gemini-3.8-flash-high"], 1)
        XCTAssertEqual(s.agyGenMetadataRowsRead, 1)
        XCTAssertEqual(s.agyModelNameRefreshes, 1)

        // Turn 2 with same model enum & name reads only gen_metadata idx=1 and skips refreshAgyModelNames().
        insertGen(db, idx: 1, data: genMetadataPB(responseId: "r1", backendModel: "gemini-3.8-flash-n", modelEnum: 10, requestedName: "gemini-3.8-flash-high"))
        insertStep(db, idx: 2, metadata: stepMetadataPB(start: now - 10, end: now - 5, tokens: 500, modelEnum: 10, responseId: "r1", generation: 1))
        try touch(url, tick: 2)

        let turn2 = scan(s)
        XCTAssertEqual(turn2.count, 1)
        XCTAssertEqual(turn2[0].model, "gemini-3.8-flash-n")
        XCTAssertEqual(turn2[0].requested, "gemini-3.8-flash-high")
        XCTAssertEqual(turn2[0].tokens, 500)
        XCTAssertEqual(turn2[0].duration, 5.0, accuracy: 0.01)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastIdx, 2)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastGenIdx, 1)
        XCTAssertEqual(s.cache.files[url.path]?.agyNames?[10]?["gemini-3.8-flash-high"], 2)
        XCTAssertEqual(s.agyGenMetadataRowsRead, 2)
        XCTAssertEqual(s.agyModelNameRefreshes, 1)
    }

    func testPreWrittenGenMetadataResolvedWithoutDoubleCountingNames() throws {
        let (db, url) = try makeDB()
        defer { sqlite3_close(db) }
        let now = Date().timeIntervalSince1970

        // Turn 1: step 1 is complete (gen 0), while gen 1 and gen 2 are already written for streaming steps 2 and 3.
        insertGen(db, idx: 0, data: genMetadataPB(responseId: "r0", backendModel: "gemini-3.8-flash", modelEnum: 10, requestedName: "gemini-3.8-flash-high"))
        insertGen(db, idx: 1, data: genMetadataPB(responseId: "r1", backendModel: "gemini-3.8-flash-fast", modelEnum: 10, requestedName: "gemini-3.8-flash-high"))
        insertGen(db, idx: 2, data: genMetadataPB(responseId: "r2", backendModel: "gemini-3.8-flash-lite", modelEnum: 10, requestedName: "gemini-3.8-flash-high"))
        insertStep(db, idx: 1, metadata: stepMetadataPB(start: now - 30, end: now - 26, tokens: 400, modelEnum: 10, responseId: "r0", generation: 0))
        insertStep(db, idx: 2, metadata: stepMetadataPB(start: now - 20, end: nil, tokens: 0, modelEnum: 10, responseId: "r1", generation: 1))
        insertStep(db, idx: 3, metadata: stepMetadataPB(start: now - 15, end: nil, tokens: 0, modelEnum: 10, responseId: "r2", generation: nil))
        try touch(url, tick: 1)

        let s = scanner()
        let turn1 = scan(s)
        XCTAssertEqual(turn1.count, 1)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastGenIdx, 2)
        XCTAssertEqual(s.cache.files[url.path]?.agyNames?[10]?["gemini-3.8-flash-high"], 3)

        // Turn 2: streaming step 2 (with generation=1) and step 3 (generation=nil, responseId="r2") complete.
        // Both gen_metadata rows are at or below agyLastGenIdx (2).
        updateStep(db, idx: 2, metadata: stepMetadataPB(start: now - 20, end: now - 16, tokens: 450, modelEnum: 10, responseId: "r1", generation: 1))
        updateStep(db, idx: 3, metadata: stepMetadataPB(start: now - 15, end: now - 11, tokens: 500, modelEnum: 10, responseId: "r2", generation: nil))
        try touch(url, tick: 2)

        let turn2 = scan(s)
        XCTAssertEqual(turn2.count, 2)
        XCTAssertEqual(turn2[0].model, "gemini-3.8-flash-fast")
        XCTAssertEqual(turn2[0].requested, "gemini-3.8-flash-high")
        XCTAssertEqual(turn2[1].model, "gemini-3.8-flash-lite")
        XCTAssertEqual(turn2[1].requested, "gemini-3.8-flash-high")
        // Targeted and fallback lookups must NOT double-count agyNames.
        XCTAssertEqual(s.cache.files[url.path]?.agyNames?[10]?["gemini-3.8-flash-high"], 3)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastGenIdx, 2)
        XCTAssertEqual(s.agyModelNameRefreshes, 1)
    }

    func testLegacyFileStateDecodingAndUpgrade() throws {
        let (db, url) = try makeDB()
        defer { sqlite3_close(db) }
        let now = Date().timeIntervalSince1970

        insertGen(db, idx: 0, data: genMetadataPB(responseId: "r0", backendModel: "gemini-3.8-flash", modelEnum: 7, requestedName: "gemini-3.8-pro"))
        insertStep(db, idx: 1, metadata: stepMetadataPB(start: now - 20, end: now - 16, tokens: 400, modelEnum: 7, responseId: "r0", generation: 0))

        // Decode a version-8 ScanCache JSON where FileState has agyNames & agyLastIdx but no agyLastGenIdx.
        let escapedPath = url.path.replacingOccurrences(of: "\"", with: "\\\"")
        let legacyJSON = """
        {
          "version": 8,
          "files": {
            "\(escapedPath)": {
              "offset": 0,
              "size": 0,
              "recentTs": {},
              "stamp": \(baseMtime),
              "agyLastIdx": 1,
              "agyNames": { "7": { "gemini-3.8-pro": 1 } }
            }
          },
          "samples": [],
          "agyModels": { "7": "gemini-3.8-pro" },
          "seen": {},
          "seenShort": {},
          "threadTiers": {}
        }
        """
        let decoded = try JSONDecoder().decode(ScanCache.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.version, ScanCache.currentVersion)
        XCTAssertNil(decoded.files[url.path]?.agyLastGenIdx)
        XCTAssertEqual(decoded.files[url.path]?.agyNames?[7]?["gemini-3.8-pro"], 1)

        // Append turn 2 and scan with the decoded legacy cache.
        insertGen(db, idx: 1, data: genMetadataPB(responseId: "r1", backendModel: "gemini-3.8-flash", modelEnum: 7, requestedName: "gemini-3.8-pro"))
        insertStep(db, idx: 2, metadata: stepMetadataPB(start: now - 10, end: now - 6, tokens: 420, modelEnum: 7, responseId: "r1", generation: 1))
        try touch(url, tick: 2)

        let s = scanner()
        s.cache = decoded
        let found = scan(s)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].model, "gemini-3.8-flash")
        XCTAssertEqual(found[0].requested, "gemini-3.8-pro")
        // Legacy upgrade runs full gen_metadata scan once and replaces agyNames (count = 2, not 3).
        XCTAssertEqual(s.cache.files[url.path]?.agyLastGenIdx, 1)
        XCTAssertEqual(s.cache.files[url.path]?.agyNames?[7]?["gemini-3.8-pro"], 2)
        XCTAssertEqual(s.agyGenMetadataRowsRead, 2)
        XCTAssertEqual(s.agyModelNameRefreshes, 1)
    }

    func testAliasTieBreakingAndRefreshTrigger() throws {
        let (db, url) = try makeDB()
        defer { sqlite3_close(db) }
        let now = Date().timeIntervalSince1970

        let s = scanner()

        // Turn 1: enum 42 logged as "gemini-4-cp" (count 1) -> winner is "gemini-4-cp".
        insertGen(db, idx: 0, data: genMetadataPB(responseId: "r0", backendModel: "backend-a", modelEnum: 42, requestedName: "gemini-4-cp"))
        insertStep(db, idx: 1, metadata: stepMetadataPB(start: now - 40, end: now - 36, tokens: 400, modelEnum: 42, responseId: "r0", generation: 0))
        try touch(url, tick: 1)
        let t1 = scan(s)
        XCTAssertEqual(t1.first?.requested, "gemini-4-cp")
        XCTAssertEqual(s.cache.agyModels[42], "gemini-4-cp")
        XCTAssertEqual(s.agyModelNameRefreshes, 1)

        // Turn 2: same winning alias -> refresh skipped.
        insertGen(db, idx: 1, data: genMetadataPB(responseId: "r1", backendModel: "backend-a", modelEnum: 42, requestedName: "gemini-4-cp"))
        insertStep(db, idx: 2, metadata: stepMetadataPB(start: now - 30, end: now - 26, tokens: 400, modelEnum: 42, responseId: "r1", generation: 1))
        try touch(url, tick: 2)
        _ = scan(s)
        XCTAssertEqual(s.cache.agyModels[42], "gemini-4-cp")
        XCTAssertEqual(s.agyModelNameRefreshes, 1)

        // Turn 3: competing alias "gemini-3.8-flash-high" (count 1 vs 2) -> refresh runs, winner stays "gemini-4-cp".
        insertGen(db, idx: 2, data: genMetadataPB(responseId: "r2", backendModel: "backend-a", modelEnum: 42, requestedName: "gemini-3.8-flash-high"))
        insertStep(db, idx: 3, metadata: stepMetadataPB(start: now - 20, end: now - 16, tokens: 400, modelEnum: 42, responseId: "r2", generation: 2))
        try touch(url, tick: 3)
        let t3 = scan(s)
        XCTAssertEqual(t3.first?.requested, "gemini-4-cp")
        XCTAssertEqual(s.cache.agyModels[42], "gemini-4-cp")
        XCTAssertEqual(s.agyModelNameRefreshes, 2)

        // Turn 4: competing alias ties at 2 vs 2 -> lexicographically smaller "gemini-3.8-flash-high" wins tie-break!
        insertGen(db, idx: 3, data: genMetadataPB(responseId: "r3", backendModel: "backend-a", modelEnum: 42, requestedName: "gemini-3.8-flash-high"))
        insertStep(db, idx: 4, metadata: stepMetadataPB(start: now - 10, end: now - 6, tokens: 400, modelEnum: 42, responseId: "r3", generation: 3))
        try touch(url, tick: 4)
        let t4 = scan(s)
        XCTAssertEqual(t4.first?.requested, "gemini-3.8-flash-high")
        XCTAssertEqual(s.cache.agyModels[42], "gemini-3.8-flash-high")
        XCTAssertEqual(s.agyModelNameRefreshes, 3)

        // Turn 5: new winner repeats -> refresh skipped.
        insertGen(db, idx: 4, data: genMetadataPB(responseId: "r4", backendModel: "backend-a", modelEnum: 42, requestedName: "gemini-3.8-flash-high"))
        insertStep(db, idx: 5, metadata: stepMetadataPB(start: now - 5, end: now - 1, tokens: 400, modelEnum: 42, responseId: "r4", generation: 4))
        try touch(url, tick: 5)
        let t5 = scan(s)
        XCTAssertEqual(t5.first?.requested, "gemini-3.8-flash-high")
        XCTAssertEqual(s.agyModelNameRefreshes, 3)
    }

    func testHundredTurnBenchmarkReadsOneRowPerTurn() throws {
        let (db, url) = try makeDB()
        defer { sqlite3_close(db) }
        let now = Date().timeIntervalSince1970
        let s = scanner()

        var totalSamples = 0
        for turn in 0..<100 {
            let genIdx = Int64(turn)
            let stepIdx = turn + 1
            let rid = "resp-\(turn)"
            insertGen(db, idx: genIdx, data: genMetadataPB(responseId: rid, backendModel: "gemini-3.8-flash", modelEnum: 1, requestedName: "gemini-3.8-flash-high"))
            insertStep(db, idx: stepIdx, metadata: stepMetadataPB(
                start: now - Double(200 - turn) - 4,
                end: now - Double(200 - turn),
                tokens: 400,
                modelEnum: 1,
                responseId: rid,
                generation: genIdx
            ))
            try touch(url, tick: turn + 1)
            totalSamples += scan(s).count
        }

        XCTAssertEqual(totalSamples, 100)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastIdx, 100)
        XCTAssertEqual(s.cache.files[url.path]?.agyLastGenIdx, 99)
        XCTAssertEqual(s.cache.files[url.path]?.agyNames?[1]?["gemini-3.8-flash-high"], 100)
        XCTAssertEqual(s.agyGenMetadataRowsRead, 100, "incremental gen_metadata watermark should read 100 rows instead of 5,050")
        XCTAssertEqual(s.agyModelNameRefreshes, 1, "unchanged enum mapping should refresh only on the first turn")
    }
}
