import XCTest
@testable import Tokometer

final class HistoryTests: XCTestCase {
    private var root: URL!
    private let calendar = Calendar.current

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func noon(daysAgo: Int) -> Date {
        calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: Date()))!.addingTimeInterval(12 * 3600)
    }
    private func day(_ daysAgo: Int) -> String { History.day(noon(daysAgo: daysAgo).timeIntervalSince1970) }
    private func sample(_ daysAgo: Int, tokens: Int = 500, model: String = "a", source: Source = .claude) -> Sample {
        Sample(source: source, model: model, end: noon(daysAgo: daysAgo).timeIntervalSince1970, duration: 5, tokens: tokens)
    }

    private func writeSession(_ name: String, _ replies: [(end: Date, tokens: Int)]) throws {
        let dir = root.appendingPathComponent(".claude/projects/p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = ISO8601DateFormatter()
        let lines = replies.enumerated().flatMap { i, r in
            [#"{"type":"user","timestamp":"\#(f.string(from: r.end.addingTimeInterval(-5)))","uuid":"u\#(i)","parentUuid":null,"message":{"content":"hi"}}"#,
             #"{"type":"assistant","timestamp":"\#(f.string(from: r.end))","uuid":"a\#(i)","parentUuid":"u\#(i)","message":{"id":"\#(name)\#(i)","model":"claude-a","usage":{"output_tokens":\#(r.tokens)}}}"#]
        }
        try (lines.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent(name + ".jsonl"), atomically: true, encoding: .utf8)
    }

    private func scanner() -> Tokometer.Scanner {
        let s = Tokometer.Scanner()
        s.home = root
        s.supportDirOverride = root.appendingPathComponent("support")
        s.openCodeDir = root; s.grokHome = root; s.piDir = root; s.ompDir = root; s.copilotHome = root
        s.antigravityRoots = (root, root)
        return s
    }

    /// What `Store.start` does.
    private func launch() -> History {
        let s = scanner()
        s.load()
        let needed = s.needsImport
        if needed { s.prepareImport() }
        _ = s.scan()
        s.save()
        if needed { s.importLogs() }
        return s.history
    }

    func testImportsOldLogsOnceAndKeepsThemAfterTheyAreDeleted() throws {
        let now = Date().addingTimeInterval(-60)
        try writeSession("old", [(noon(daysAgo: 100), 500), (noon(daysAgo: 100).addingTimeInterval(60), 20)])
        try writeSession("new", [(now, 300), (now.addingTimeInterval(10), 30)])

        for _ in 0..<2 {   // a second launch changes nothing
            let h = launch()
            let old = try XCTUnwrap(h.days[day(100)]?["claude|claude-a"])
            XCTAssertEqual([old.count, old.tokens, old.short, old.shortTokens, old.hours?[12]], [1, 500, 1, 20, 520])
            let today = h.days.values.compactMap { $0["claude|claude-a"] }
            XCTAssertEqual(today.reduce(0) { $0 + $1.count }, 2)
            XCTAssertEqual(today.reduce(0) { $0 + ($1.short ?? 0) }, 2)
        }

        try FileManager.default.removeItem(at: root.appendingPathComponent(".claude"))
        // Last ran long ago, so the next launch reads the logs again and finds none.
        let url = root.appendingPathComponent("support/history.json")
        var saved = try JSONDecoder().decode(History.self, from: Data(contentsOf: url))
        saved.updatedAt -= 10 * 86400
        try JSONEncoder().encode(saved).write(to: url)
        XCTAssertEqual(launch().days[day(100)]?["claude|claude-a"]?.count, 1)
    }

    func testReadsWhatItMissedWhileNotRunning() throws {
        try writeSession("a", [(noon(daysAgo: 6), 500)])
        _ = launch()
        try writeSession("b", [(noon(daysAgo: 3), 400), (noon(daysAgo: 3).addingTimeInterval(60), 400)])
        let url = root.appendingPathComponent("support/history.json")
        var saved = try JSONDecoder().decode(History.self, from: Data(contentsOf: url))
        saved.updatedAt = noon(daysAgo: 5).timeIntervalSince1970
        try JSONEncoder().encode(saved).write(to: url)
        let h = launch()
        XCTAssertEqual(h.days[day(3)]?["claude|claude-a"]?.count, 2)
        XCTAssertEqual(h.days[day(6)]?["claude|claude-a"]?.count, 1)
    }

    func testReportsLogsThatCantBeRead() throws {
        try writeSession("ok", [(Date().addingTimeInterval(-60), 500)])
        try writeSession("locked", [(Date().addingTimeInterval(-60), 500)])
        let locked = root.appendingPathComponent(".claude/projects/p/locked.jsonl").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        let s = scanner()
        for _ in 0..<2 {   // still reported once its state is cached
            _ = s.scan()
            XCTAssertEqual(s.logs[.claude]?.count, 2)
            XCTAssertEqual(s.logs[.claude]?.unreadable, 1)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked)
        _ = s.scan()
        XCTAssertEqual(s.logs[.claude]?.unreadable, 0)
    }

    func testReportsADatabaseOnlyWhenItKeepsFailing() throws {
        let s = scanner(), now = Date().timeIntervalSince1970
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let db = root.appendingPathComponent("opencode.db")
        try Data("not a database, but long enough to be checked".utf8).write(to: db)
        _ = s.scan()
        XCTAssertEqual(s.logs[.opencode], LogStatus(count: 1, changed: s.logs[.opencode]!.changed, unreadable: 0))
        s.countFailing(now: now + 700)
        XCTAssertEqual(s.logs[.opencode]?.unreadable, 1)
        s.noteQuery(.opencode, path: db.path, ok: true)
        _ = s.scan()   // fails again, but only just
        XCTAssertEqual(s.logs[.opencode]?.unreadable, 0)
    }

    func testHealth() {
        let now = Date().timeIntervalSince1970
        func problem(changed ago: Double, unreadable: Int = 0, lastReply daysAgo: Int?) -> String? {
            var h = History()
            if let daysAgo { h.add(sample(daysAgo)) }
            let logs = [Source.claude: LogStatus(count: 1, changed: now - ago, unreadable: unreadable)]
            return SourceHealth.all(logs: logs, history: h, now: now)[0].problem
        }
        XCTAssertNil(problem(changed: 3600, lastReply: 0))
        XCTAssertNil(problem(changed: 60, lastReply: nil))             // first prompt just sent
        XCTAssertNil(problem(changed: 5 * 86400, lastReply: 5))        // not used lately
        XCTAssertNotNil(problem(changed: 3600, lastReply: 5))          // written to, but nothing understood
        XCTAssertNotNil(problem(changed: 3600, unreadable: 1, lastReply: 0))
        XCTAssertTrue(SourceHealth.all(logs: [:], history: History(), now: now).isEmpty)
    }

    func testMergeTakesTheFullerDayPerToolAndNeverToday() {
        var kept = History(), logged = History()
        for _ in 0..<3 { kept.add(sample(5)) }                    // logs partly gone
        logged.add(sample(5))
        kept.add(sample(5, source: .codex))                       // logs show more, under another key
        for _ in 0..<2 { logged.add(sample(5, model: "b", source: .codex)) }
        kept.add(sample(0))
        for _ in 0..<9 { logged.add(sample(0)) }
        kept.merge(logged, before: day(0))
        XCTAssertEqual(kept.days[day(5)]?.mapValues(\.count), ["claude|a": 3, "codex|b": 2])
        XCTAssertEqual(kept.days[day(0)]?["claude|a"]?.count, 1)
    }

    func testOldDaysKeepFewerSpeedsButTheSameTotalsAndSpread() {
        var h = History()
        for i in 1...400 { h.add(sample(40, tokens: 200 + i * 5)) }
        let before = h.days[day(40)]!["claude|a"]!
        h.compact()
        let after = h.days[day(40)]!["claude|a"]!
        XCTAssertEqual(after.values.count, History.oldCap)
        XCTAssertEqual([after.count, after.tokens], [before.count, before.tokens])
        XCTAssertEqual(after.values.max(), before.values.max())
        XCTAssertEqual(Store.median(after.values.map(Double.init)), Store.median(before.values.map(Double.init)), accuracy: 5)
    }
}
