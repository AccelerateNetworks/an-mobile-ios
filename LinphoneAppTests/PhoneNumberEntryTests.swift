import XCTest
@testable import LinphoneApp

/// Every row of the shared phone number entry table, plus the cases around it that must keep today's behaviour.
final class PhoneNumberEntryTests: XCTestCase {

	private let one: PhoneNumberEntry.Result = .numbers(["12065551234"])

	func testPlainSpellings() {
		for typed in ["12065551234", "2065551234", "+1 (206) 555-1234", "206.555.1234", "1-206-555-1234", "206 555 1234",
					  "(206)555-1234", "+1 206 555 1234"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), one, typed)
		}
	}

	func testFullWidthDashesAndMarks() {
		XCTAssertEqual(PhoneNumberEntry.parse("＋１ ２０６ ５５５ １２３４"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("206\u{2013}555\u{2013}1234"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("206\u{2212}555\u{2014}1234"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("\u{200E}+1 206 555 1234\u{200F}"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("206\u{00A0}555\u{202F}1234"), one)
	}

	func testWordsAroundTheNumber() {
		XCTAssertEqual(PhoneNumberEntry.parse("call me at 206-555-1234 thanks!"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("Dan's cell: (206)555-1234 (mobile)"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("call Dan (206) 715-5700 thx"), .numbers(["12067155700"]))
	}

	func testExtensionsAfterTheNumberAreDropped() {
		for typed in ["206-555-1234 x55", "206-555-1234 ext. 55", "206-555-1234 extension 55", "206-555-1234 #55",
					  "206-555-1234,55", "206-555-1234;55", "206-555-1234 55"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), one, typed)
		}
	}

	func testUris() {
		for typed in ["tel:+1-206-555-1234", "tel:2065551234;ext=12", "TEL:+12065551234", "sms:+12065551234?body=hi",
					  "smsto:2065551234", "sip:+12065551234@example.com", "sips:12065551234@example.com;transport=tls",
					  "callto:2065551234", "mms://+12065551234", "tel:%2B1%20206%20555%201234", "tel:+1-206-555-1234;phone-context=example.com"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), one, typed)
		}
	}

	func testSeveralNumbersMakeOneGroup() {
		let two: PhoneNumberEntry.Result = .numbers(["12065551234", "14255559876"])
		for typed in ["sms:+12065551234,+14255559876", "206-555-1234, 425-555-9876", "206-555-1234; 425-555-9876",
					  "206-555-1234\n425-555-9876", "206-555-1234 and 425-555-9876", "206-555-1234 or 425-555-9876",
					  "206 555 1234 425 555 9876", "smsto:2065551234,4255559876?body=hello"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), two, typed)
		}
		XCTAssertEqual(PhoneNumberEntry.parse("206-555-1234, +1 206 555 1234"), one, "a number given twice is one member")
	}

	func testOtherDigitsNextToTheNumber() {
		XCTAssertEqual(PhoneNumberEntry.parse("12/26 206-555-1234"), one)
		XCTAssertEqual(PhoneNumberEntry.parse("Order 12 / 2065551234"), one)
	}

	func testRejects() {
		XCTAssertEqual(PhoneNumberEntry.parse("555-1234"), .reject(.missingAreaCode))
		XCTAssertEqual(PhoneNumberEntry.parse("+44 20 7946 0958"), .reject(.notNorthAmerica))
		XCTAssertEqual(PhoneNumberEntry.parse("011 44 20 7946 0958"), .reject(.notNorthAmerica))
		XCTAssertEqual(PhoneNumberEntry.parse("1-106-555-1234"), .reject(.invalidNumber))
		XCTAssertEqual(PhoneNumberEntry.parse("206-055-1234"), .reject(.invalidNumber))
		XCTAssertEqual(PhoneNumberEntry.parse("20655512"), .reject(.invalidNumber))
		XCTAssertEqual(PhoneNumberEntry.parse("tel:+442079460958"), .reject(.notNorthAmerica))
	}

	func testTodaysBehaviourKept() {
		for typed in ["12345", "101", "9998", "*9196", "3dprinters", "alice", "Dan", "1-800-FLOWERS", "sip:alice@example.com",
					  "sip:conf@206.209.87.68", "dan@206.555.1234", "", "   ", "206", "2065", "206555"] {
			XCTAssertEqual(PhoneNumberEntry.parse(typed), .unchanged, typed)
		}
	}

	func testDisplay() {
		XCTAssertEqual(PhoneNumberEntry.display("12065551234"), "(206) 555-1234")
		XCTAssertEqual(PhoneNumberEntry.display("101"), "101")
	}

	func testMessages() {
		XCTAssertEqual(PhoneNumberEntry.message(for: .missingAreaCode), "Add the area code")
		XCTAssertEqual(PhoneNumberEntry.message(for: .notNorthAmerica), "Texting reaches US and Canada numbers only")
		XCTAssertFalse(PhoneNumberEntry.message(for: .invalidNumber).hasPrefix("phone_number_entry"))
	}
}

/// Group titles made only of numbers show as (206) 209-8768, without the user's own number.
final class GroupTitleTests: XCTestCase {

	func testWebMadeSubjectWithoutOwnNumber() {
		XCTAssertEqual(GroupTitle.display(subject: "+1 206-209-8768, +1 206-739-3026, +1 425-555-9876",
										  participantUsernames: ["12067393026", "14255559876"]),
					   "(206) 739-3026, (425) 555-9876")
	}

	func testWithoutParticipantsEveryNumberIsShown() {
		XCTAssertEqual(GroupTitle.display(subject: "+1 206-209-8768, +1 206-739-3026", participantUsernames: []),
					   "(206) 209-8768, (206) 739-3026")
	}

	func testOnlyOwnNumberInSubjectShowsTheMembers() {
		XCTAssertEqual(GroupTitle.display(subject: "+1 206-209-8768", participantUsernames: ["12067393026"]),
					   "(206) 739-3026")
	}

	func testRealSubjectsAreKept() {
		for subject in ["Family", "Team 206", "Call 206-209-8768 later", "Office, +1 206-209-8768", "", "101, 102"] {
			XCTAssertEqual(GroupTitle.display(subject: subject, participantUsernames: ["12067393026"]), subject, subject)
		}
	}
}

/// Typing, delivered and read notices are not sent where a phone (SMS/MMS) is on the other end.
final class PhoneNumberPeerTests: XCTestCase {

	func testNumbers() {
		for user in ["12065551234", "+12065551234", "2065551234"] {
			XCTAssertTrue(PhoneNumberPeer.isNumber(user), user)
		}
		for user in ["101", "9998", "alice", "12345", "1062098768", "+442079460958", "", nil] as [String?] {
			XCTAssertFalse(PhoneNumberPeer.isNumber(user), user ?? "nil")
		}
	}

	func testTypingNotices() {
		XCTAssertFalse(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: true, peerUsername: "12065551234", memberUsernames: []))
		XCTAssertTrue(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: true, peerUsername: "101", memberUsernames: []))
		XCTAssertFalse(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: false, peerUsername: "conf",
														  memberUsernames: ["12065551234", "14255559876"]))
		XCTAssertTrue(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: false, peerUsername: "conf",
														 memberUsernames: ["12065551234", "101"]))
		XCTAssertTrue(PhoneNumberPeer.sendsTypingNotices(isBasicOneToOne: false, peerUsername: "conf", memberUsernames: []))
	}

	func testReadNotices() {
		XCTAssertFalse(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: true, peerUsername: "12065551234"))
		XCTAssertTrue(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: true, peerUsername: "101"))
		XCTAssertTrue(PhoneNumberPeer.sendsReadNotices(isBasicOneToOne: false, peerUsername: "conf"))
	}
}
