import XCTest
@testable import Cotabby

/// Pins who a mail is taken to be for: every recipient is one plain address, or nobody is known. A
/// wrong yes here would put one person's stored mail into a mail to someone else.
final class ComposeRecipientParserTests: XCTestCase {
    private func audience(
        to toField: ComposeRecipientField, cc ccField: ComposeRecipientField = .absent, bcc bccField: ComposeRecipientField = .absent
    ) -> [String]? {
        ComposeRecipientParser.audience(to: toField, cc: ccField, bcc: bccField)?.addresses
    }

    func test_everyFieldCountsAndTheUnionIsNormalized() {
        XCTAssertEqual(audience(to: .entries(["Can@Example.com", " ayse@example.com "]), cc: .empty), ["ayse@example.com", "can@example.com"])
        XCTAssertEqual(audience(to: .entries(["can@example.com"]), cc: .entries(["ayse@example.com", "CAN@example.com"])),
                       ["ayse@example.com", "can@example.com"])
        XCTAssertEqual(audience(to: .entries(["ayse@example.com"]), bcc: .entries(["boss@example.com"])),
                       ["ayse@example.com", "boss@example.com"], "a Bcc'd person reads the text too")
        XCTAssertEqual(audience(to: .empty, bcc: .entries(["ayse@example.com"])), ["ayse@example.com"])
        XCTAssertEqual(audience(to: .entries(["first.last+tag@mail.example.co.uk"])), ["first.last+tag@mail.example.co.uk"])
    }

    func test_aFieldThatIsNotKnownForCertainRefusesTheAudience() {
        let ayse = ComposeRecipientField.entries(["ayse@example.com"])
        XCTAssertNil(audience(to: ayse, cc: .failed), "an unread Cc is not a missing Cc")
        XCTAssertNil(audience(to: ayse, bcc: .failed))
        XCTAssertNil(audience(to: .failed, cc: ayse))
        XCTAssertNil(audience(to: .absent, cc: ayse))
        XCTAssertNil(audience(to: .empty, cc: .empty, bcc: .empty), "nobody yet")
        XCTAssertNil(audience(to: ayse, cc: .entries([])), "recipients that gave no entry")
    }

    func test_anythingButABareAddressRefusesTheWholeAudience() {
        let refused = [
            "", " ", "Ayşe", "ayse",
            "\"ayse@example.com\" <mallory@example.net>", "ayse@example.com <mallory@example.net>", "<ayse@example.com>",
            "'ayse@example.com'", "mailto:ayse@example.com",
            "ayse@example.com, can@example.com", "ayse@example.com;can@example.com", "ayse@example.com can@example.com",
            "ayse@example.com,", "ayse@@example.com", "ayse@mallory@example.com",
            "@example.com", "ayse@", "ayse@example", "ayse@.com", "ayse@example.", "ayse@example..com",
            "ayşe@example.com", "\u{0430}yse@example.com", "ayse@ex\u{0430}mple.com", "ayse\u{FF20}example.com",
            "\u{212A}an@example.com",  // The Kelvin sign, which lowercases to an ASCII k.
            "ayse@example.com\u{200B}", "\u{202E}ayse@example.com", "ayse@example.com\u{301}", "\u{A0}ayse@example.com",
            "ayse@example.com\n", "\tayse@example.com", "ay\u{0}se@example.com"
        ]
        for entry in refused {
            XCTAssertNil(audience(to: .entries([entry])), entry.debugDescription)
            XCTAssertNil(audience(to: .entries(["can@example.com"]), cc: .entries(["deniz@example.com", entry])),
                         "never a partial list: \(entry.debugDescription)")
        }
    }
}
