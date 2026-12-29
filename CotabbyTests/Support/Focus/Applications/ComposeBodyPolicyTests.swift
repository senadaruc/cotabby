import XCTest
@testable import Cotabby

/// Pins where a compose window's recipients may be read at all: only in the body of a mail app.
final class ComposeBodyPolicyTests: XCTestCase {
    func test_onlyAMailAppsBodyIsAskedForItsRecipients() {
        func asks(_ bundle: String, _ role: String, secure: Bool = false) -> Bool {
            ComposeBodyPolicy.mightBeComposeBody(bundleIdentifier: bundle, role: role, isSecure: secure)
        }
        XCTAssertTrue(asks("com.apple.mail", "AXWebArea"))
        XCTAssertTrue(asks("com.microsoft.Outlook", "AXTextArea"))
        XCTAssertFalse(asks("com.apple.mail", "AXTextField"), "a header row or the search box")
        XCTAssertFalse(asks("com.apple.mail", "AXWebArea", secure: true))
        for bundle in ["net.whatsapp.WhatsApp", "com.google.Chrome", "com.apple.TextEdit", "com.apple.mail.other"] {
            XCTAssertFalse(asks(bundle, "AXWebArea"), bundle)
        }
    }
}
