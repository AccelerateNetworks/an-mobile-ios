import XCTest
@testable import LinphoneApp

/// Numbers typed or picked for a call, a conversation or a group go out in the PBX's form (11 digits, no plus),
/// show as (206) 209-8768, and a conversation kept under +1 merges with the one under 1.
final class PbxNumberFormTests: XCTestCase {

	func testEveryNanpSpellingGivesThePbxForm() {
		for typed in ["+12062098768", "12062098768", "2062098768", "(206) 209-8768", "1-206-209-8768", "+1 206 209 8768", "206.209.8768"] {
			XCTAssertEqual(WireNumberCanonicalizer.canonicalWire(typed), "12062098768", typed)
		}
	}

	func testExtensionsNamesAndOtherCountriesAreKept() {
		for typed in ["101", "9998", "*9196", "3dprinters", "+442071234567", "1062098768"] {
			XCTAssertEqual(WireNumberCanonicalizer.canonicalWire(typed), typed, typed)
		}
	}

	func testSuggestionTitleShowsTheNumberWithoutPrefix() {
		XCTAssertEqual(PhoneNumberDisplayFormatter.formatForDisplay("sips:+12062098768@pbx.example.com"), "(206) 209-8768")
		XCTAssertEqual(PhoneNumberDisplayFormatter.formatForDisplay("sip:12062098768@pbx.example.com"), "(206) 209-8768")
		XCTAssertEqual(PhoneNumberDisplayFormatter.formatForDisplay("sip:101@pbx.example.com"), "101")
	}

	func testPlusOneAndOneConversationsAreOne() {
		XCTAssertEqual(ConversationAliasMerger.canonicalPeerUri("sips:+12062098768@pbx.example.com", preferredScheme: "sip"),
					   ConversationAliasMerger.canonicalPeerUri("sip:12062098768@pbx.example.com", preferredScheme: "sip"))
		XCTAssertEqual(ConversationAliasMerger.canonicalPeerUri("sip:+12062098768@pbx.example.com"), "sip:12062098768@pbx.example.com")
	}
}
