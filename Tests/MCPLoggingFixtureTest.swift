import Foundation

@main
struct MCPLoggingFixtureTest {
    static func main() throws {
        print("Running MCPLoggingFixtureTest...")
        try testUnifiedLogParsing()
        try testLegacyLogParsing()
        try testSafariProbeAndLifecycleExclusion()
        print("All MCPLoggingFixtureTest cases passed successfully!")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else {
            throw NSError(domain: "MCPLoggingFixtureTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    // MARK: - 1. Unified Log Parsing
    private static func testUnifiedLogParsing() throws {
        // Success case
        let line1 = "[mcp:list_inbox_items:req-001] completed [status=success] [elapsed_ms=25] [detail=ok]"
        let p1 = MCPLogLineParser.parse(line: line1)
        try require(p1.tool == "list_inbox_items", "Expected tool list_inbox_items, got \(String(describing: p1.tool))")
        try require(p1.requestID == "req-001", "Expected requestID req-001, got \(String(describing: p1.requestID))")
        try require(p1.status == .success, "Expected status .success, got \(String(describing: p1.status))")
        try require(p1.durationMs == 25, "Expected duration 25, got \(String(describing: p1.durationMs))")

        // Failure case
        let line2 = "[mcp:get_inbox_item:req-002] failed [status=failure] [code=NOT_FOUND] [elapsed_ms=8]"
        let p2 = MCPLogLineParser.parse(line: line2)
        try require(p2.tool == "get_inbox_item", "Expected tool get_inbox_item, got \(String(describing: p2.tool))")
        try require(p2.requestID == "req-002", "Expected requestID req-002, got \(String(describing: p2.requestID))")
        try require(p2.status == .failure, "Expected status .failure, got \(String(describing: p2.status))")
        try require(p2.durationMs == 8, "Expected duration 8, got \(String(describing: p2.durationMs))")

        // Timeout case
        let line3 = "[mcp:extract_boss_job:req-003] timeout [status=timeout] [elapsed_ms=120000]"
        let p3 = MCPLogLineParser.parse(line: line3)
        try require(p3.tool == "extract_boss_job", "Expected tool extract_boss_job, got \(String(describing: p3.tool))")
        try require(p3.requestID == "req-003", "Expected requestID req-003, got \(String(describing: p3.requestID))")
        try require(p3.status == .timeout, "Expected status .timeout, got \(String(describing: p3.status))")
        try require(p3.durationMs == 120000, "Expected duration 120000, got \(String(describing: p3.durationMs))")

        // Queued & Claimed stage
        let lineQueued = "[mcp:create_application:req-004] queued"
        let pQueued = MCPLogLineParser.parse(line: lineQueued)
        try require(pQueued.status == .queued, "Expected status .queued")
        try require(pQueued.stage == "queued", "Expected stage queued")

        let lineClaimed = "[mcp:create_application:req-004] claimed"
        let pClaimed = MCPLogLineParser.parse(line: lineClaimed)
        try require(pClaimed.status == .claimed, "Expected status .claimed")
        try require(pClaimed.stage == "claimed", "Expected stage claimed")
    }

    // MARK: - 2. Legacy Log Parsing
    private static func testLegacyLogParsing() throws {
        // Legacy extract_boss_job success
        let leg1 = "[extract:legacy-101] result_received success (title: Senior Engineer)"
        let pLeg1 = MCPLogLineParser.parse(line: leg1)
        try require(pLeg1.tool == "extract_boss_job", "Expected tool extract_boss_job")
        try require(pLeg1.requestID == "legacy-101", "Expected req ID legacy-101")
        try require(pLeg1.status == .success, "Expected status .success")

        // Legacy extract_boss_job failure
        let leg2 = "[extract:legacy-102] result_received failure (error: Tab closed)"
        let pLeg2 = MCPLogLineParser.parse(line: leg2)
        try require(pLeg2.requestID == "legacy-102", "Expected req ID legacy-102")
        try require(pLeg2.status == .failure, "Expected status .failure")

        // Legacy extract_boss_job timeout
        let leg3 = "[extract:legacy-103] timeout"
        let pLeg3 = MCPLogLineParser.parse(line: leg3)
        try require(pLeg3.requestID == "legacy-103", "Expected req ID legacy-103")
        try require(pLeg3.status == .timeout, "Expected status .timeout")

        // Legacy read success
        let legRead = "[read:legacy-201] completed"
        let pRead = MCPLogLineParser.parse(line: legRead)
        try require(pRead.requestID == "legacy-201", "Expected req ID legacy-201")
        try require(pRead.status == .success, "Expected status .success")

        // Legacy create failure
        let legCreate = "[create:legacy-301] failed"
        let pCreate = MCPLogLineParser.parse(line: legCreate)
        try require(pCreate.requestID == "legacy-301", "Expected req ID legacy-301")
        try require(pCreate.status == .failure, "Expected status .failure")

        // Legacy iPhone frame
        let legIPhone = "[iphone-frame:legacy-401] completed"
        let pIPhone = MCPLogLineParser.parse(line: legIPhone)
        try require(pIPhone.tool == "capture_current_iphone_frame", "Expected tool capture_current_iphone_frame")
        try require(pIPhone.requestID == "legacy-401", "Expected req ID legacy-401")
        try require(pIPhone.status == .success, "Expected status .success")
    }

    // MARK: - 3. Probe and Lifecycle Exclusion
    private static func testSafariProbeAndLifecycleExclusion() throws {
        let probeLine = "[safari-probe:boss] probe status: ok, heartbeat"
        let parsedProbe = MCPLogLineParser.parse(line: probeLine)
        try require(parsedProbe.requestID == nil, "Safari probe lines must NOT have requestID")

        let lifecycleLine = "[lifecycle 2026-11-23] start entered"
        let parsedLifecycle = MCPLogLineParser.parse(line: lifecycleLine)
        try require(parsedLifecycle.requestID == nil, "Lifecycle lines must NOT have requestID")

        let genericLine = "MCP Server listening on http://127.0.0.1:3333"
        let parsedGeneric = MCPLogLineParser.parse(line: genericLine)
        try require(parsedGeneric.requestID == nil, "Server raw output must NOT have requestID")
    }
}
