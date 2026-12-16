import XCTest
@testable import StreamDriveCore

/// Settings' Agent Logins page: names checked before a credential is made, credentials joined with their folder rules,
/// and the folder browser's listing.
final class ParaAirCloudAgentLoginsTests: XCTestCase {
    private static func credential(_ suffix: String, name: String, created: String, used: String? = nil,
                                   revoked: String? = nil) -> ParaAirCloudServiceCredential {
        ParaAirCloudServiceCredential(id: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0" + suffix, name: name, createdAt: created,
                                      createdBy: "maya@example.com", lastUsedAt: used, revokedAt: revoked)
    }

    private static func rule(credential: String? = nil, email: String? = nil, role: String? = nil, path: String,
                             access: String) -> ParaAirCloudAccessRule {
        ParaAirCloudAccessRule(userId: email.map { _ in "usr_01J9ZX5Q4WJ3M8K2V7N6R1T0YB" }, email: email, role: role,
                               credential: credential, name: credential.map { _ in "agent" }, path: path, access: access,
                               updatedAt: "2026-12-01T09:00:00.000Z")
    }

    private static func entry(_ path: String, _ kind: NodeKind) -> FileEntry {
        FileEntry(id: 1, path: path, kind: kind, size: 0, modifiedNanoseconds: 0, version: "v1")
    }

    func testValidNameTrimsAndRefusesWhatTheServiceWouldOrShouldNotKeep() {
        XCTAssertEqual(ParaAirCloudAgentLogins.validName("  Finance collector \n"), "Finance collector")
        XCTAssertNil(ParaAirCloudAgentLogins.validName(""))
        XCTAssertNil(ParaAirCloudAgentLogins.validName("   \n"))
        XCTAssertEqual(ParaAirCloudAgentLogins.validName(String(repeating: "a", count: 100))?.count, 100)
        XCTAssertNil(ParaAirCloudAgentLogins.validName(String(repeating: "a", count: 101)), "over the service's 100")
        // 50 emoji are 100 UTF-16 units; 51 are over, though only 51 characters.
        XCTAssertNotNil(ParaAirCloudAgentLogins.validName(String(repeating: "🤖", count: 50)))
        XCTAssertNil(ParaAirCloudAgentLogins.validName(String(repeating: "🤖", count: 51)))
        XCTAssertNil(ParaAirCloudAgentLogins.validName("line\nbreak"), "a line break inside")
        XCTAssertNil(ParaAirCloudAgentLogins.validName("tab\there"))
        XCTAssertNil(ParaAirCloudAgentLogins.validName("pcs_cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YB.abc"), "a pasted token")
        XCTAssertNil(ParaAirCloudAgentLogins.validName("my pcs_ thing"))
    }

    func testLoginsJoinFoldersAndPutActiveNewestFirstThenRevoked() throws {
        let old = Self.credential("YA", name: "Old", created: "2026-11-01T09:00:00Z", used: "2026-12-10T08:00:00.000Z")
        let new = Self.credential("YB", name: "New", created: "2026-12-01T09:00:00.000Z")
        let gone = Self.credential("YC", name: "Gone", created: "2026-10-01T09:00:00Z", revoked: "2026-11-05T09:00:00Z")
        let goneLater = Self.credential("YD", name: "Gone later", created: "2026-10-01T09:00:00Z", revoked: "2026-12-05T09:00:00Z")
        let rules = [
            Self.rule(credential: old.id, path: "/inbox", access: "create"),
            Self.rule(credential: old.id, path: "/admin/finance", access: "write"),
            Self.rule(credential: gone.id, path: "/stale", access: "read"),
            Self.rule(credential: new.id, path: "/reports", access: "mystery"),
            Self.rule(credential: "cred_01J9ZX5Q4WJ3M8K2V7N6R1T0ZZ", path: "/other", access: "read"),
            Self.rule(email: "jonas@example.com", path: "/inbox", access: "read"),
            Self.rule(role: "members", path: "/", access: "write"),
        ]
        let logins = ParaAirCloudAgentLogins.logins(credentials: [old, gone, new, goneLater], rules: rules)
        XCTAssertEqual(logins.map(\.credential.name), ["New", "Old", "Gone later", "Gone"])
        XCTAssertEqual(logins[1].folders, [.init(path: "/admin/finance", access: .write), .init(path: "/inbox", access: .create)],
                       "its own rules only, by path")
        XCTAssertEqual(logins[0].folders, [], "a level the app doesn't know is left out")
        XCTAssertEqual(logins[3].folders, [], "a revoked login has no folders")
        XCTAssertEqual(logins.map(\.isActive), [true, true, false, false])
        XCTAssertEqual(ParaAirCloudAgentLogins.activeCount(logins), 2)
        XCTAssertEqual(logins[0].id, new.id)
    }

    func testDatesReadBothServiceForms() {
        XCTAssertNotNil(ParaAirCloudAgentLogins.date("2026-12-01T09:00:00.000Z"))
        XCTAssertNotNil(ParaAirCloudAgentLogins.date("2026-12-01T09:00:00Z"))
        XCTAssertNil(ParaAirCloudAgentLogins.date(nil))
        XCTAssertNil(ParaAirCloudAgentLogins.date("yesterday"))
    }

    func testSubfoldersAreFoldersOnlyByNameWithoutParaAirsOwn() {
        let entries = [Self.entry("/reports", .directory), Self.entry("/notes.txt", .file), Self.entry("/Admin", .directory),
                       Self.entry("/.streamdrive", .directory), Self.entry("/folder 10", .directory), Self.entry("/folder 9", .directory)]
        XCTAssertEqual(ParaAirCloudAgentLogins.subfolders(entries), ["/Admin", "/folder 9", "/folder 10", "/reports"])
        XCTAssertEqual(ParaAirCloudAgentLogins.subfolders([Self.entry("/admin/x", .directory), Self.entry("/admin/y.txt", .file)]),
                       ["/admin/x"])
    }

    func testParentAndName() {
        XCTAssertNil(ParaAirCloudAgentLogins.parent(of: "/"))
        XCTAssertEqual(ParaAirCloudAgentLogins.parent(of: "/admin"), "/")
        XCTAssertEqual(ParaAirCloudAgentLogins.parent(of: "/admin/finance"), "/admin")
        XCTAssertEqual(ParaAirCloudAgentLogins.name(of: "/"), "/")
        XCTAssertEqual(ParaAirCloudAgentLogins.name(of: "/admin/finance"), "finance")
    }

    func testGrantLevelsAreTheThreeTheAppOffers() {
        XCTAssertEqual(ParaAirCloudAgentLogins.grantLevels, [.read, .create, .write])
        XCTAssertEqual(ParaAirCloudAgentLogins.activeLimit, 20)
    }

    /// The public inits the app's fixtures use build the same values the service's JSON decodes to.
    func testPublicInitsMatchDecodedValues() throws {
        let json = Data(#"{"id":"cred_01J9ZX5Q4WJ3M8K2V7N6R1T0YA","name":"Old","createdAt":"2026-11-01T09:00:00Z","createdBy":"maya@example.com","lastUsedAt":null,"revokedAt":null}"#.utf8)
        let decoded = try JSONDecoder().decode(ParaAirCloudServiceCredential.self, from: json)
        XCTAssertEqual(decoded, Self.credential("YA", name: "Old", created: "2026-11-01T09:00:00Z"))
        let made = ParaAirCloudCreatedCredential(credential: decoded, token: "pcs_" + decoded.id + ".secret")
        XCTAssertFalse(String(describing: made).contains("secret"), "printing a made credential leaves the token out")
        XCTAssertFalse(String(reflecting: made).contains("secret"))
    }
}
