import Foundation

@main
struct NativeJobInboxIPCCompatibilityTest {
    static func main() async throws {
        let current = NativeJobInboxSaveResult(protocolVersion: NativeJobInboxIPC.protocolVersion, operationID: "fixture", status: .enriched, inboxID: "inbox_0001", similarInboxIDs: [], errorCode: nil, message: nil, enrichedFields: ["company.name"], conflictingFields: ["job.salary_text"])
        let roundTrip = try JSONDecoder().decode(NativeJobInboxSaveResult.self, from: JSONEncoder().encode(current))
        precondition(roundTrip == current)
        let target = URL(string: "https://www.zhipin.com/job_detail/AbC-123.html?securityId=one")!
        let safari = URL(string: "https://m.zhipin.com/mpa/html/weijd/weijd-job/AbC-123?securityId=two")!
        let differentID = URL(string: "https://www.zhipin.com/job_detail/abc-123.html")!
        let impostor = URL(string: "https://www.zhipin.com.example.org/job_detail/AbC-123.html")!
        let identity = SafariJobTabIdentity(url: target)
        precondition(identity == .bossJob("AbC-123") && identity == SafariJobTabIdentity(url: safari))
        precondition(identity != SafariJobTabIdentity(url: differentID) && identity != SafariJobTabIdentity(url: impostor))
        let normalized = URL(string: "https://WWW.ZHIPIN.COM:443/example?x=1#details")!
        let original = URL(string: "https://www.zhipin.com/example?x=1")!
        precondition(SafariJobTabIdentity(url: normalized) == SafariJobTabIdentity(url: original))
        let urls = [differentID, safari, target, safari]
        for windows in [
            [[0, 1]],
            [[0, 1, 2]],
            [[0, 1], [2]],
            [[0, 1, 2], [3]]
        ] {
            var visitedWindows: [[Int]] = []
            var visitedTabs: [Int] = []
            let match = await SafariTabLocatorIPC.firstMatchingTab(
                .bossJob("AbC-123"), windows: windows,
                tabs: { visitedWindows.append($0); return $0 },
                url: { visitedTabs.append($0); return urls[$0] },
                isCurrent: { true }
            )
            guard case .found(1) = match else { fatalError("Expected the first exact tab") }
            precondition(visitedWindows == [windows[0]] && visitedTabs == [0, 1])
        }

        for (windows, readable, current, expected) in [
            ([[0]], true, true, SafariTabLocatorIPC.Result.notFound),
            ([[0, 1]], false, true, .permissionDenied),
            ([[0, 1]], true, false, .timedOut)
        ] {
            let match = await SafariTabLocatorIPC.firstMatchingTab(
                .bossJob("AbC-123"), windows: windows,
                tabs: { $0 },
                url: { readable || $0 != 0 ? urls[$0] : nil },
                isCurrent: { current }
            )
            guard case let .failed(result) = match, result == expected else { fatalError("Expected \(expected)") }
        }
        print("Native Job Inbox IPC and Safari first-match tests passed")
    }
}
