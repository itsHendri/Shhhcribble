import XCTest
@testable import ShhhcribbleCore

/// The keychain calls need a provisioned build, so the test host cannot make
/// them; what is pinned here is the item's shape and what counts as usable.
final class MailboxCredentialsTests: XCTestCase {

    func testTheItemRoundTripsAsOnePayload() throws {
        let url = URL(string: "https://mailbox.example.workers.dev")!
        let data = try MailboxCredentials.encode(url: url, token: "abc")
        let back = MailboxCredentials.decode(data)
        XCTAssertEqual(back?.url, url)
        XCTAssertEqual(back?.token, "abc")
    }

    func testTheJSONKeysAreTheAgreedOnes() throws {
        let data = try MailboxCredentials.encode(url: URL(string: "https://a.example")!, token: "t")
        let object = try JSONSerialization.jsonObject(with: data) as? [String: String]
        XCTAssertEqual(Set(object?.keys ?? [:].keys), ["url", "token"])
        XCTAssertNotNil(MailboxCredentials.decode(Data(#"{"url":"https://b.example","token":"x"}"#.utf8)))
    }

    func testOnlyHttpsWithATokenIsUsable() {
        XCTAssertNil(MailboxCredentials.decode(Data(#"{"url":"http://b.example","token":"x"}"#.utf8)))
        XCTAssertNil(MailboxCredentials.decode(Data(#"{"url":"https://b.example","token":""}"#.utf8)))
        XCTAssertNil(MailboxCredentials.decode(Data("not json".utf8)))
        XCTAssertThrowsError(try MailboxCredentials.save(url: URL(string: "http://b.example")!, token: "x"))
    }

    func testTheItemIsWhatThePhoneLooksFor() {
        XCTAssertEqual(MailboxCredentials.accessGroup, "L9T3PX7HVH.com.shhhcribble.shared")
        XCTAssertEqual(MailboxCredentials.service, "com.shhhcribble.mailbox")
        XCTAssertEqual(MailboxCredentials.account, "receiver")
    }
}
