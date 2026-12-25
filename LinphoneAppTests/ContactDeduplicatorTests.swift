import XCTest
@testable import LinphoneApp

final class ContactDeduplicatorTests: XCTestCase {
	func testRemovesStaleProvisionedVCard4ListWhenConfigUrlRotatesAndLeavesUserCardDavUntouched() {
		let activeUrl = "https://pbx.callpipe.com/directory/vcard?token=new-token"
		let lists = [
			ContactDeduplicator.FriendListDescriptor(
				index: 0,
				displayName: "Native address-book",
				uri: "",
				isVCard4Directory: false,
				isProtectedBuiltIn: true,
				friendCount: 120
			),
			ContactDeduplicator.FriendListDescriptor(
				index: 1,
				displayName: "User CardDAV 1",
				uri: "https://dav.example.com/books/shared",
				isVCard4Directory: false,
				isProtectedBuiltIn: false,
				friendCount: 10
			),
			ContactDeduplicator.FriendListDescriptor(
				index: 2,
				displayName: "User CardDAV 2",
				uri: "https://dav.example.com/books/shared",
				isVCard4Directory: false,
				isProtectedBuiltIn: false,
				friendCount: 10
			),
			ContactDeduplicator.FriendListDescriptor(
				index: 3,
				displayName: "https://pbx.callpipe.com/directory/vcard?token=old-token",
				uri: "https://pbx.callpipe.com/directory/vcard?token=old-token",
				isVCard4Directory: true,
				isProtectedBuiltIn: false,
				friendCount: 50
			),
			ContactDeduplicator.FriendListDescriptor(
				index: 4,
				displayName: activeUrl,
				uri: activeUrl,
				isVCard4Directory: true,
				isProtectedBuiltIn: false,
				friendCount: 50
			),
		]

		XCTAssertEqual(
			[3],
			ContactDeduplicator.selectStaleOrDuplicateVCard4ListsToRemove(lists, activeProvisionedUri: activeUrl)
		)
	}

	func testTieBreakOnEqualVCard4FriendCountKeepsEarliestUnlessPreferredSpecified() {
		let url = "https://pbx.callpipe.com/directory/vcard"
		let lists = [
			ContactDeduplicator.FriendListDescriptor(
				index: 0,
				displayName: url,
				uri: url,
				isVCard4Directory: true,
				isProtectedBuiltIn: false,
				friendCount: 25
			),
			ContactDeduplicator.FriendListDescriptor(
				index: 1,
				displayName: url,
				uri: url,
				isVCard4Directory: true,
				isProtectedBuiltIn: false,
				friendCount: 25
			),
		]

		XCTAssertEqual([1], ContactDeduplicator.selectStaleOrDuplicateVCard4ListsToRemove(lists, activeProvisionedUri: url))
		XCTAssertEqual(
			[0],
			ContactDeduplicator.selectStaleOrDuplicateVCard4ListsToRemove(lists, activeProvisionedUri: url, preferredKeepIndex: 1)
		)
	}

	func testCollapsesExactNativeAndDirectoryDuplicateAndPreservesSipPresenceEntry() {
		let candidates = [
			ContactDeduplicator.ContactCandidate(
				index: 0,
				nativePointer: 1001,
				displayName: "  jane   doe ",
				phoneNumbers: ["(425) 555-0199"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 1,
				nativePointer: 1002,
				displayName: "Jane Doe",
				phoneNumbers: [],
				sipUris: ["sip:14255550199@customer.sip.callpipe.com"],
				isNative: false,
				isReadOnly: true,
				isStarred: false
			),
		]

		XCTAssertEqual([1], ContactDeduplicator.deduplicateIndices(candidates))
	}

	func testKeepsSupersetContactOrderIndependentlyAcrossThreeEntries() {
		let candidates = [
			ContactDeduplicator.ContactCandidate(
				index: 0,
				nativePointer: 2001,
				displayName: "Alex Smith",
				phoneNumbers: ["(206) 555-0100"],
				sipUris: [],
				isNative: false,
				isReadOnly: true,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 1,
				nativePointer: 2002,
				displayName: "Alex Smith",
				phoneNumbers: ["(425) 555-0199"],
				sipUris: [],
				isNative: false,
				isReadOnly: true,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 2,
				nativePointer: 2003,
				displayName: "Alex Smith",
				phoneNumbers: ["+1 206-555-0100", "14255550199"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
		]

		XCTAssertEqual([2], ContactDeduplicator.deduplicateIndices(candidates))
	}

	func testNeverCollapsesDistinctPeopleSharingMainCompanyLine() {
		let candidates = [
			ContactDeduplicator.ContactCandidate(
				index: 0,
				nativePointer: 3001,
				displayName: "Alice Support",
				phoneNumbers: ["(206) 555-0100"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 1,
				nativePointer: 3002,
				displayName: "Bob Sales",
				phoneNumbers: ["12065550100"],
				sipUris: [],
				isNative: false,
				isReadOnly: true,
				isStarred: false
			),
		]

		XCTAssertEqual([0, 1], ContactDeduplicator.deduplicateIndices(candidates))
	}

	func testNeverCollapsesTwoDistinctNativeAddressBookContacts() {
		let candidates = [
			ContactDeduplicator.ContactCandidate(
				index: 0,
				nativePointer: 3501,
				displayName: "Sam Patel",
				phoneNumbers: ["(206) 555-0100"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 1,
				nativePointer: 3502,
				displayName: "Sam Patel",
				phoneNumbers: ["12065550100"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
		]

		XCTAssertEqual([0, 1], ContactDeduplicator.deduplicateIndices(candidates))
	}

	func testKeepsSameNamedContactsWithDisjointEndpointsSoNoNumberIsLost() {
		let candidates = [
			ContactDeduplicator.ContactCandidate(
				index: 0,
				nativePointer: 4001,
				displayName: "Chris Lee",
				phoneNumbers: ["(425) 555-0188"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 1,
				nativePointer: 4002,
				displayName: "Chris Lee",
				phoneNumbers: [],
				sipUris: ["sip:101@customer.sip.callpipe.com"],
				isNative: false,
				isReadOnly: true,
				isStarred: false
			),
		]

		XCTAssertEqual([0, 1], ContactDeduplicator.deduplicateIndices(candidates))
	}

	func testCollapsesSameUnderlyingNativePointerReturnedTwiceByMagicSearch() {
		let candidates = [
			ContactDeduplicator.ContactCandidate(
				index: 0,
				nativePointer: 5555,
				displayName: "Taylor Jones",
				phoneNumbers: ["2065550101"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
			ContactDeduplicator.ContactCandidate(
				index: 1,
				nativePointer: 5555,
				displayName: "Taylor Jones",
				phoneNumbers: ["2065550101"],
				sipUris: [],
				isNative: true,
				isReadOnly: false,
				isStarred: false
			),
		]

		XCTAssertEqual([0], ContactDeduplicator.deduplicateIndices(candidates))
	}
}
