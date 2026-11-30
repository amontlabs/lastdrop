import CryptoKit
import Foundation

/// The promotional credits in a Claude account's Console organizations: the monthly API credits Max and Ultra
/// include, which expire at the end of each billing cycle, and any other credit Anthropic granted there. They live
/// in the Console, not on the subscription, so the Claude Code sign-in can't read them: lastdrop keeps the Console's
/// own website session (`sessionKey`) per Claude account, from a sign-in in its Console window.
enum ConsoleCredits {
    static let base = "https://platform.claude.com"
    static let service = "lastdrop"

    /// The keychain account holding a Claude account's Console session.
    static func sessionItem(_ accountKey: String) -> String { "console-session.\(accountKey)" }

    /// The Console's own browser: the session is a website one, so the requests look like the site's.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    struct Reading: Sendable {
        var credits: [ExpiringCredit]
        /// Why they couldn't be read, for the panel.
        var problem: String?
    }

    /// The Console reads its credits every 15 minutes; so does lastdrop. A failed request keeps the last answer.
    private static let cache = HourlyCache<Reading>(interval: 15 * 60)

    /// Nil when the account has no Console sign-in.
    static func reading(accountKey: String) async -> Reading? {
        guard let session = Keychain.readOwn(service: service, account: sessionItem(accountKey)), !session.isEmpty else { return nil }
        // Keyed by the session too, so a new sign-in is read at once.
        let digest = SHA256.hash(data: Data(session.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return await cache.value("\(accountKey)|\(digest)") {
            do {
                return Reading(credits: try await fetch(session: session))
            } catch ProviderError.unauthorized(let message) {
                return Reading(credits: [], problem: message)
            }
        }
    }

    static func signOut(accountKey: String) {
        Keychain.delete(service: service, account: sessionItem(accountKey))
    }

    // MARK: Requests

    static func headers(session: String) -> [String: String] {
        ["Cookie": "sessionKey=\(session)", "Accept": "application/json", "User-Agent": userAgent,
         "Referer": "\(base)/settings/billing"]
    }

    private static func get(_ path: String, session: String) async throws -> (Any, HTTPURLResponse) {
        var request = HTTP.request(base + path, headers: headers(session: session))
        // The cookie is set by hand: what the console answers with must not replace it.
        request.httpShouldHandleCookies = false
        return try await HTTP.json(request)
    }

    static let expired = "Console sign-in expired. Sign in again: Settings → Accounts → ⋯ → Show API credits."

    /// The organizations the session belongs to, from `/api/account`. Throws `unauthorized` when the session
    /// isn't valid: the sign-in window uses this to tell a working session.
    static func organizations(session: String) async throws -> [Organization] {
        let (body, http) = try await get("/api/account", session: session)
        if http.statusCode == 401 || http.statusCode == 403 { throw ProviderError.unauthorized(expired) }
        guard (200..<300).contains(http.statusCode) else { throw ProviderError.http(http.statusCode) }
        guard let root = body as? [String: Any] else { throw ProviderError.invalidResponse }
        return organizations(from: root)
    }

    static func fetch(session: String, now: Date = .now) async throws -> [ExpiringCredit] {
        let orgs = chosen(try await organizations(session: session))
        var credits: [ExpiringCredit] = []
        var refused: Int?
        var read = false
        for org in orgs.prefix(6) {
            let (body, http) = try await get("/api/organizations/\(org.uuid)/prepaid/credits", session: session)
            guard (200..<300).contains(http.statusCode), let root = body as? [String: Any] else {
                refused = http.statusCode
                continue
            }
            read = true
            credits += Self.credits(from: root, organization: orgs.count > 1 ? org.name : nil, now: now)
        }
        if !read, let refused {
            throw ProviderError.unauthorized("The Console didn't share its credits (HTTP \(refused)). Reading them takes the Admin or Billing role.")
        }
        return credits
    }

    // MARK: Mapping (pure)

    struct Organization: Equatable, Sendable {
        var uuid: String
        var name: String?
        /// Whether its capabilities include the API; nil when the answer didn't list them.
        var isAPI: Bool?
    }

    /// `{"memberships": [{"organization": {"uuid", "name", "capabilities": ["api", …]}}]}`.
    static func organizations(from root: [String: Any]) -> [Organization] {
        (root.array("memberships") ?? []).compactMap { membership in
            guard let org = membership.dict("organization"), let uuid = org.string("uuid"), !uuid.isEmpty else { return nil }
            let capabilities = org["capabilities"] as? [String]
            return Organization(uuid: uuid, name: org.string("name"), isAPI: capabilities.map { $0.contains { $0.hasPrefix("api") } })
        }
    }

    /// The Console organizations: an account's claude.ai organization is skipped when the answer says which is which.
    static func chosen(_ orgs: [Organization]) -> [Organization] {
        let api = orgs.filter { $0.isAPI != false }
        return api.isEmpty ? orgs : api
    }

    /// The Billing page's Promotional credits table: `{"promo_tranches": [{"name", "granted_amount_minor_units",
    /// "remaining_amount_minor_units", "currency", "expires_at", "shown_expires_at"}]}`. Amounts are in cents, as
    /// the page reads them. Spent and expired credits are left out.
    static func credits(from root: [String: Any], organization: String?, now: Date = .now) -> [ExpiringCredit] {
        (root.array("promo_tranches") ?? []).compactMap { tranche in
            guard let remaining = tranche.double("remaining_amount_minor_units"), remaining > 0 else { return nil }
            let expires = Dates.iso(tranche.string("shown_expires_at")) ?? Dates.iso(tranche.string("expires_at"))
            if let expires, expires <= now { return nil }
            let granted = tranche.double("granted_amount_minor_units").flatMap { $0 > 0 ? $0 / 100 : nil }
            let name = tranche.string("name")?.trimmingCharacters(in: .whitespaces)
            let place = organization.map { "the Console organization “\($0)”" } ?? "your Console organization"
            return ExpiringCredit(label: name?.isEmpty == false ? name! : "API credits", remaining: remaining / 100, granted: granted,
                                  expiresAt: expires, note: "For the Claude API, in \(place). Unused credit is lost when it expires.",
                                  inConsole: true)
        }
    }
}
