import XCTest
@testable import LastDrop

final class ExpiringCreditsTests: LastDropTestCase {
    private func obj(_ json: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    }

    // MARK: Claude's usage answer

    func testClaudeReadsTheThreeCreditKinds() {
        let root = obj("""
        {"cinder_cove": {"utilization": 25, "resets_at": "2026-12-20T08:00:00.123456+00:00"},
         "wattle_ember": {"label": "Fable credit", "utilization": 40, "resets_at": "2026-12-15T00:00:00+00:00",
                          "limit_dollars": 50, "used_dollars": 20, "remaining_dollars": 30,
                          "periods": [{"starts_at": "2026-12-01T00:00:00+00:00", "ends_at": "2026-12-15T00:00:00+00:00"},
                                      {"starts_at": "2026-12-15T00:00:00+00:00", "ends_at": "2026-12-31T00:00:00+00:00"}]},
         "promo_credits": [
            {"program_id": "model_promo_fable", "label": "Fable promotion", "utilization": 10, "resets_at": null},
            {"program_id": "winter", "label": "Winter credit", "utilization": 0, "resets_at": "2027-01-05T00:00:00Z",
             "limit_dollars": 100, "used_dollars": 0, "terms_line": "Terms apply."},
            {"program_id": "broken", "label": "  ", "utilization": 0}]}
        """)
        let credits = ClaudeProvider.expiringCredits(from: root)
        XCTAssertEqual(credits.map(\.label), ["Claude Code and Cowork credit", "Fable credit", "Winter credit"])

        let cove = credits[0]
        XCTAssertEqual(cove.remainingPercent, 75)
        XCTAssertEqual(cove.amount, "75% left")
        XCTAssertFalse(cove.renews)
        XCTAssertNotNil(cove.expiresAt)

        // A later period follows: the credit renews on its date rather than ending.
        let ember = credits[1]
        XCTAssertEqual(ember.amount, "$30.00 of $50.00 left")
        XCTAssertTrue(ember.renews)
        XCTAssertEqual(ember.note?.hasSuffix("Unused credit doesn't carry over."), true)

        let winter = credits[2]
        XCTAssertEqual(winter.remaining, 100)
        XCTAssertFalse(winter.renews)
        XCTAssertEqual(winter.note, "Terms apply.")
        XCTAssertFalse(winter.inConsole)
    }

    func testClaudeWithoutCreditsHasNone() {
        let root = obj(#"{"cinder_cove": null, "wattle_ember": null, "promo_credits": null, "seven_day": {"utilization": 8}}"#)
        XCTAssertTrue(ClaudeProvider.expiringCredits(from: root).isEmpty)
    }

    // MARK: Console

    func testConsoleKeepsTheConsoleOrganizations() {
        let root = obj("""
        {"memberships": [{"organization": {"uuid": "chat-org", "name": "Personal", "capabilities": ["chat", "claude_max"]}},
                         {"organization": {"uuid": "api-org", "name": "Mine", "capabilities": ["api", "api_individual"]}},
                         {"organization": {"name": "no id"}}]}
        """)
        let orgs = ConsoleCredits.organizations(from: root)
        XCTAssertEqual(orgs.map(\.uuid), ["chat-org", "api-org"])
        XCTAssertEqual(ConsoleCredits.chosen(orgs).map(\.uuid), ["api-org"])
        // Without capabilities in the answer, every organization is asked.
        let bare = [ConsoleCredits.Organization(uuid: "a", name: nil, isAPI: nil), .init(uuid: "b", name: nil, isAPI: false)]
        XCTAssertEqual(ConsoleCredits.chosen(bare).map(\.uuid), ["a"])
        XCTAssertEqual(ConsoleCredits.chosen([.init(uuid: "b", name: nil, isAPI: false)]).map(\.uuid), ["b"])
    }

    func testConsoleReadsThePromotionalTranches() {
        let now = Date(timeIntervalSince1970: 1_796_000_000)   // 2026-11-30
        let root = obj("""
        {"amount": 20000, "promo_tranches": [
            {"id": "t1", "name": "Max plan API credits", "granted_amount_minor_units": 20000, "remaining_amount_minor_units": 14320,
             "currency": "USD", "expires_at": "2026-12-14T00:00:00Z", "shown_expires_at": "2026-12-13T23:59:59Z"},
            {"id": "t2", "name": null, "granted_amount_minor_units": 500, "remaining_amount_minor_units": 500, "expires_at": null},
            {"id": "spent", "granted_amount_minor_units": 1000, "remaining_amount_minor_units": 0, "expires_at": "2027-01-01T00:00:00Z"},
            {"id": "gone", "granted_amount_minor_units": 1000, "remaining_amount_minor_units": 300, "expires_at": "2026-11-01T00:00:00Z"}]}
        """)
        let credits = ConsoleCredits.credits(from: root, organization: nil, now: now)
        XCTAssertEqual(credits.map(\.label), ["Max plan API credits", "API credits"])
        XCTAssertEqual(credits[0].remaining, 143.2)
        XCTAssertEqual(credits[0].granted, 200)
        XCTAssertEqual(credits[0].amount, "$143.20 of $200.00 left")
        XCTAssertEqual(credits[0].expiresAt, Dates.iso("2026-12-13T23:59:59Z"))
        XCTAssertTrue(credits.allSatisfy(\.inConsole))
        XCTAssertNil(credits[1].expiresAt)
        XCTAssertEqual(ConsoleCredits.credits(from: root, organization: "Mine", now: now)[0].note?.contains("“Mine”"), true)
    }

    func testConsoleSessionItemIsPerAccount() {
        XCTAssertEqual(ConsoleCredits.sessionItem("claude-2"), "console-session.claude-2")
        XCTAssertTrue(ConsoleSignInWindow.isConsole(".claude.com"))
        XCTAssertTrue(ConsoleSignInWindow.isConsole("platform.claude.com"))
        XCTAssertFalse(ConsoleSignInWindow.isConsole(".claude.ai"))
        XCTAssertFalse(ConsoleSignInWindow.isConsole("evilclaude.com"))
    }

    // MARK: Showing them

    func testACreditIsShownUntilItIsGoneOrSpent() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let live = ExpiringCredit(label: "API credits", remaining: 10, granted: 100, expiresAt: now.addingTimeInterval(60))
        XCTAssertTrue(live.isCurrent(now: now))
        XCTAssertFalse(live.isCurrent(now: now.addingTimeInterval(61)))
        XCTAssertFalse(ExpiringCredit(label: "x", remaining: 0, granted: 100).isCurrent(now: now))
        // Spent, but it comes back in full on its date.
        XCTAssertTrue(ExpiringCredit(label: "x", remaining: 0, granted: 100, expiresAt: now.addingTimeInterval(60), renews: true).isCurrent(now: now))
        XCTAssertEqual(ExpiringCredit(label: "x", remaining: 12).amount, "$12.00 left")
    }
}
