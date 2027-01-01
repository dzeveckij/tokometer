import XCTest
import SQLite3
@testable import Tokometer

/// The tools in MoreTools.swift, plus OpenCode's forks. Record shapes come from each tool's source code.
final class MoreToolsTests: XCTestCase {
    private var home: URL!
    /// When the reply under test ended: a whole second, as some tools store nothing finer.
    private let end = Date().timeIntervalSince1970.rounded() - 60

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func scanner() -> Tokometer.Scanner {
        let s = Tokometer.Scanner()
        s.home = home
        return s
    }

    private func iso(_ t: Double) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    private func write(_ path: String, _ text: String) throws -> String {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func database(_ path: String, _ sql: String) throws -> String {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var error: UnsafeMutablePointer<CChar>?
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, &error), SQLITE_OK, error.map { String(cString: $0) } ?? "")
        return url.path
    }

    /// Finds the replies in a full scan, in a scan of just the changed file, and not again after either.
    private func check(_ path: String, _ source: Source, _ expected: [(model: String, seconds: Double, tokens: Int)],
                       file: StaticString = #filePath, line: UInt = #line) {
        for dirty in [nil, [path], [path + "-wal"]] as [Set<String>?] {
            if dirty == [path + "-wal"], !path.hasSuffix(".db") { continue }
            let s = scanner()
            let found = s.scan(dirtyPaths: dirty).sorted { $0.end < $1.end }
            XCTAssertEqual(found.map(\.source), expected.map { _ in source }, file: file, line: line)
            XCTAssertEqual(found.map(\.model), expected.map(\.model), file: file, line: line)
            XCTAssertEqual(found.map(\.tokens), expected.map(\.tokens), file: file, line: line)
            for (a, b) in zip(found, expected) { XCTAssertEqual(a.duration, b.seconds, accuracy: 0.01, file: file, line: line) }
            XCTAssertEqual(found.last?.end ?? 0, end, accuracy: 0.01, file: file, line: line)
            XCTAssertTrue(s.scan(dirtyPaths: dirty).isEmpty, file: file, line: line)
            XCTAssertTrue(s.scan().isEmpty, file: file, line: line)
        }
    }

    func testGemini() throws {
        func reply(_ id: String, _ t: Double, _ output: Int, tools: Double? = nil) -> String {
            let calls = tools.map { #","toolCalls":[{"id":"c","name":"shell","args":{},"status":"success","timestamp":"\#(iso($0))"}]"# } ?? ""
            return #"{"id":"\#(id)","timestamp":"\#(iso(t))","type":"gemini","content":"ok","thoughts":[],"tokens":{"input":9,"output":\#(output),"cached":0,"thoughts":100,"tool":0,"total":0},"model":"gemini-3-pro"\#(calls)}"#
        }
        let path = try write(".gemini/tmp/project/chats/session-2026-12-24T10-00-abc.jsonl", [
            #"{"sessionId":"s","projectHash":"h","startTime":"\#(iso(end - 100))","lastUpdated":"\#(iso(end - 100))","kind":"main"}"#,
            #"{"$set":{"messages":[{"id":"u","timestamp":"\#(iso(end - 50))","type":"user","content":[{"text":"go"}]}]}}"#,
            reply("a", end - 40, 300),
            reply("a", end - 40, 300, tools: end - 40),   // tool scheduled
            reply("a", end - 40, 300, tools: end - 20),   // tool done
            reply("b", end, 900),
        ].joined(separator: "\n") + "\n")
        // The second call starts when the tool finished, not when the first reply did.
        check(path, .gemini, [("gemini-3-pro", 10, 400), ("gemini-3-pro", 20, 1000)])
    }

    func testQwen() throws {
        func event(_ id: String, _ t: Double, input: Int, output: Int, thoughts: Int, total: Int, extra: String = "") -> String {
            #"{"uuid":"\#(id)","sessionId":"s","timestamp":"\#(iso(t))","type":"system","cwd":"/p","subtype":"ui_telemetry","systemPayload":{"uiEvent":{"event.name":"qwen-code.api_response","event.timestamp":"\#(iso(t))","response_id":"\#(id)","model":"qwen4-coder","duration_ms":8000,"input_token_count":\#(input),"output_token_count":\#(output),"thoughts_token_count":\#(thoughts),"total_token_count":\#(total)\#(extra)}}}"#
        }
        let path = try write(".qwen/projects/-p/chats/s.jsonl", [
            #"{"uuid":"x","type":"assistant","timestamp":"\#(iso(end))","model":"qwen4-coder","usageMetadata":{"candidatesTokenCount":400}}"#,
            event("inside", end - 20, input: 50, output: 400, thoughts: 100, total: 450),
            event("side", end - 10, input: 50, output: 400, thoughts: 0, total: 450, extra: #","timing_excluded":true"#),
            event("ontop", end, input: 50, output: 400, thoughts: 100, total: 550),
        ].joined(separator: "\n") + "\n")
        check(path, .qwen, [("qwen4-coder", 8, 400), ("qwen4-coder", 8, 500)])
    }

    func testKimi() throws {
        let ms = { (t: Double) in Int(t * 1000) }
        let path = try write(".kimi-code/sessions/wd_p/s1/agents/main/wire.jsonl", [
            #"{"type":"llm.request","turnStep":"0.1","model":"kimi-code/kimi-k3","time":\#(ms(end - 60))}"#,
            #"{"type":"usage.record","model":"__kimi_env_model__","usageScope":"turn","time":\#(ms(end - 50)),"usage":{"inputOther":10,"output":500}}"#,
            #"{"type":"usage.record","model":"kimi-code/kimi-k3","usageScope":"session","time":\#(ms(end - 49)),"usage":{"inputOther":10,"output":500}}"#,
            #"{"type":"context.append_loop_event","time":\#(ms(end - 5)),"event":{"type":"step.begin","uuid":"n"}}"#,
            #"{"type":"usage.record","model":"kimi-code/kimi-k3","usageScope":"turn","time":\#(ms(end)),"usage":{"inputOther":10,"output":600}}"#,
            #"{"type":"context.append_loop_event","time":\#(ms(end + 9)),"event":{"type":"step.end","uuid":"n"}}"#,
        ].joined(separator: "\n") + "\n")
        check(path, .kimi, [("kimi-k3", 10, 500), ("kimi-k3", 5, 600)])
    }

    func testCline() throws {
        let ms = { (t: Double) in Int(t * 1000) }
        let path = try write(".cline/data/sessions/s1/s1.messages.json", """
        {"version":1,"messages":[
          {"id":"m1","role":"user","content":[],"ts":\(ms(end - 40))},
          {"id":"m2","role":"assistant","content":[],"ts":\(ms(end - 30)),"modelInfo":{"id":"claude-sonnet-5","provider":"anthropic"},"metrics":{"inputTokens":5,"outputTokens":400}},
          {"id":"m3","role":"user","content":[],"ts":\(ms(end - 4))},
          {"id":"m4","role":"assistant","content":[],"ts":\(ms(end)),"modelInfo":{"id":"grok-code","provider":"cline"},"metrics":{"inputTokens":5,"outputTokens":800}}]}
        """)
        check(path, .cline, [("anthropic/claude-sonnet-5", 10, 400), ("grok-code", 4, 800)])
    }

    func testJunie() throws {
        let path = try write(".junie/sessions/session-261224-101010/events.jsonl", """
        {"timestampMs":\(Int(end * 1000)),"event":{"agentEvent":{"kind":"AgentStateUpdatedEvent","text":"LlmResponseMetadataEvent"}}}
        {"timestampMs":\(Int(end * 1000)),"event":{"agentEvent":{"kind":"LlmResponseMetadataEvent","modelUsage":[{"model":"claude-opus-5","inputTokens":10,"outputTokens":700,"time":7000}]}}}\n
        """)
        check(path, .junie, [("claude-opus-5", 7, 700)])
    }

    func testHermes() throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        let stamp = f.string(from: Date(timeIntervalSince1970: end))
        let path = try write(".hermes/logs/agent.log", """
        \(stamp) INFO gateway.run: started
        \(stamp) INFO [20261224_1] agent.conversation_loop: API call #1: model=m provider=p in=? out=? total=? latency=9.0s usage=unavailable
        \(stamp) INFO [20261224_1] agent.conversation_loop: API call #2: model=hermes-5 provider=nous in=243703 out=1521 total=245224 latency=30.2s cache=235008/243703 (96%) id=r1\n
        """)
        check(path, .hermes, [("nous/hermes-5", 30.2, 1521)])
    }

    func testGoose() throws {
        let path = try database(".local/share/goose/sessions/sessions.db", """
        CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, message_id TEXT, session_id TEXT NOT NULL, role TEXT NOT NULL, content_json TEXT NOT NULL, created_timestamp INTEGER NOT NULL, timestamp TIMESTAMP, tokens INTEGER, metadata_json TEXT);
        INSERT INTO messages (message_id, session_id, role, content_json, created_timestamp, metadata_json) VALUES
          ('u', 's', 'user', '[]', \(Int(end - 9)), '{"userVisible":true,"agentVisible":true}'),
          ('old', 's', 'assistant', '[]', \(Int(end - 5)), '{"userVisible":true,"agentVisible":false}'),
          ('none', 's', 'assistant', '[]', \(Int(end - 5)), NULL),
          ('a', 's', 'assistant', '[]', \(Int(end)), '{"userVisible":true,"agentVisible":true,"inference":{"provider":"openai","requestedModel":"gpt-6","resolvedModel":"gpt-6.1"},"usage":{"inputTokens":9,"outputTokens":600,"elapsedMs":12000}}');
        """)
        check(path, .goose, [("openai/gpt-6.1", 12, 600)])
    }

    func testDevin() throws {
        let path = try database(".local/share/devin/cli/sessions.db", """
        CREATE TABLE sessions (id TEXT PRIMARY KEY, model TEXT NOT NULL);
        CREATE TABLE message_nodes (row_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, node_id INTEGER NOT NULL, parent_node_id INTEGER, chat_message TEXT NOT NULL, created_at INTEGER NOT NULL, metadata TEXT);
        INSERT INTO sessions VALUES ('s', 'swe-2');
        INSERT INTO message_nodes (session_id, node_id, chat_message, created_at) VALUES
          ('s', 1, '{"role":"user","content":"go"}', \(Int(end - 9))),
          ('s', 2, '{"role":"assistant","content":"x","metadata":{"request_id":"r1","generation_model":"swe-2-fast","metrics":{"input_tokens":5,"output_tokens":900,"total_time_ms":3000}}}', \(Int(end))),
          ('s', 3, '{"role":"assistant","content":"copy","metadata":{"request_id":"r1","generation_model":"swe-2-fast","metrics":{"input_tokens":5,"output_tokens":900,"total_time_ms":3000}}}', \(Int(end)));
        """)
        check(path, .devin, [("swe-2-fast", 3, 900)])
    }

    func testOpenCodeForks() throws {
        for (dir, name, source) in [("kilo", "kilo.db", Source.kilo), ("mimocode", "mimocode-beta.db", .mimo)] {
            let ms = { (t: Double) in Int(t * 1000) }
            let path = try database(".local/share/\(dir)/\(name)", """
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, data TEXT);
            CREATE TABLE session_message (id TEXT PRIMARY KEY, type TEXT, time_updated INTEGER, data TEXT);
            INSERT INTO message VALUES
              ('text', 's', 0, 1, '{"role":"assistant","modelID":"glm-5.2","providerID":"zai","time":{"created":\(ms(end - 30)),"completed":\(ms(end - 20))},"tokens":{"input":1,"output":300,"reasoning":100}}'),
              ('tool', 's', 0, 2, '{"role":"assistant","modelID":"glm-5.2","providerID":"\(source.rawValue)","time":{"created":\(ms(end - 5)),"completed":\(ms(end + 50))},"tokens":{"input":1,"output":500,"reasoning":0}}');
            INSERT INTO part VALUES
              ('p1', 'tool', '{"type":"text","time":{"start":\(ms(end - 4)),"end":\(ms(end - 2))}}'),
              ('p2', 'tool', '{"type":"tool","state":{"status":"completed","time":{"start":\(ms(end)),"end":\(ms(end + 49))}}}'),
              ('p3', 'tool', '{"type":"step-finish"}');
            """)
            check(path, source, [("zai/glm-5.2", 10, 400), ("glm-5.2", 5, 500)])
            try FileManager.default.removeItem(atPath: path)
        }
    }

    func testReadsOnlyWhatWasAppended() throws {
        let line = { (t: Double) in #"{"timestampMs":\#(Int(t * 1000)),"event":{"agentEvent":{"kind":"LlmResponseMetadataEvent","modelUsage":[{"model":"m","outputTokens":700,"time":7000}]}}}"# + "\n" }
        let path = try write(".junie/sessions/a/events.jsonl", line(end - 10))
        let s = scanner()
        XCTAssertEqual(s.scan().count, 1)
        let h = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        h.seekToEndOfFile(); h.write(Data(line(end).utf8)); try h.close()
        XCTAssertEqual(s.scan(dirtyPaths: [path]).map(\.end), [end])
        XCTAssertEqual(s.logs[.junie]?.count, 1)
        XCTAssertTrue(s.watchedRootPaths().contains { $0.hasSuffix("/.junie/sessions") })
    }
}
