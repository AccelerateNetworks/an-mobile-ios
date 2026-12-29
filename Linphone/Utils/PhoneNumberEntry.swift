import Foundation

/// A number typed, pasted or shared to start a conversation, in any form: "call Dan (206) 715-5700 thx",
/// "+1 206.555.1234", "tel:+1-206-555-1234", "sms:+12065551234,+14255559876". Pure: no core, no account.
///
/// US and Canada numbers come back in the PBX's form, 1NXXNXXXXXX. Extensions, short codes, SIP user names
/// and anything else that holds no full number come back as `.unchanged`, so the caller keeps its usual path.
enum PhoneNumberEntry {

	enum Reject: Equatable {
		/// 7 digits: a local number without its area code
		case missingAreaCode
		/// +44…, 011…: texting reaches US and Canada numbers only
		case notNorthAmerica
		/// Area code or exchange starting with 0 or 1, or a digit count no US/Canada number has
		case invalidNumber
	}

	enum Result: Equatable {
		/// One or more numbers, 1NXXNXXXXXX, in the order typed, without repeats
		case numbers([String])
		case reject(Reject)
		/// Not a phone number entry: keep today's behaviour (extension, short code, SIP user, name, vanity number)
		case unchanged
	}

	/// The message shown in place of a suggestion when the entry is refused.
	static func message(for reject: Reject) -> String {
		switch reject {
		case .missingAreaCode:
			return NSLocalizedString("phone_number_entry_add_area_code", comment: "")
		case .notNorthAmerica:
			return NSLocalizedString("phone_number_entry_us_canada_only", comment: "")
		case .invalidNumber:
			return NSLocalizedString("phone_number_entry_invalid", comment: "")
		}
	}

	/// (206) 555-1234 for 12065551234; anything else as given.
	static func display(_ wire: String) -> String {
		let chars = Array(wire)
		guard chars.count == 11, chars[0] == "1", chars.allSatisfy({ $0.isASCII && $0.isNumber }) else { return wire }
		return "(\(String(chars[1...3]))) \(String(chars[4...6]))-\(String(chars[7...10]))"
	}

	static func parse(_ input: String) -> Result {
		let text = clean(input)
		if text.isEmpty { return .unchanged }
		if let recipients = uriRecipients(text) {
			if recipients.isEmpty { return .unchanged }
			return combine(recipients.flatMap { candidates(in: $0) })
		}
		// a SIP address typed (alice@pbx, conf@206.209.87.68): not a number, even with digits in it
		if text.contains("@") { return .unchanged }
		return combine(candidates(in: text))
	}

	/// The single number a text holds when the text is nothing but that number ("+1 206-209-8768"), else nil.
	/// Used for titles made of numbers, where words around a number mean it is a real subject.
	static func bareNumber(_ input: String) -> String? {
		let text = clean(input)
		guard !text.isEmpty, text.unicodeScalars.allSatisfy({ bareNumberChars.contains($0) }) else { return nil }
		if case .numbers(let numbers) = parse(text), numbers.count == 1 {
			return numbers[0]
		}
		return nil
	}

	// MARK: - Clean-up

	private static let invisible: Set<UInt32> = Set(Array(0x200B...0x200F) + Array(0x202A...0x202E) + Array(0x2066...0x2069) + [0xFEFF])
	private static let dashes: Set<UInt32> = Set(Array(0x2010...0x2015) + [0x2212])
	private static let spaces: Set<UInt32> = Set([0x00A0, 0x202F, 0x205F, 0x3000] + Array(0x2000...0x200A))
	private static let bareNumberChars = CharacterSet(charactersIn: "0123456789+-.() ")

	/// NFKC (full-width digits and plus), no zero-width or direction marks, one kind of dash and space.
	static func clean(_ input: String) -> String {
		var out = String.UnicodeScalarView()
		for scalar in input.precomposedStringWithCompatibilityMapping.unicodeScalars {
			if invisible.contains(scalar.value) { continue }
			if dashes.contains(scalar.value) {
				out.append("-")
			} else if spaces.contains(scalar.value) {
				out.append(" ")
			} else {
				out.append(scalar)
			}
		}
		return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
	}

	// MARK: - URIs

	private static let numberSchemes: Set<String> = ["tel", "callto"]
	private static let messageSchemes: Set<String> = ["sms", "smsto", "mms", "mmsto"]
	private static let sipSchemes: Set<String> = ["sip", "sips"]

	/// The recipients of a tel:, sms:, smsto:, mms:, mmsto:, callto: or numeric sip:/sips: URI; nil when the text is
	/// not one of those; empty for a sip: URI whose user part is not a number (a SIP address: today's path).
	private static func uriRecipients(_ text: String) -> [String]? {
		guard let colon = text.firstIndex(of: ":") else { return nil }
		let scheme = text[..<colon].lowercased()
		guard numberSchemes.contains(scheme) || messageSchemes.contains(scheme) || sipSchemes.contains(scheme) else {
			return nil
		}
		var rest = String(text[text.index(after: colon)...])
		if rest.hasPrefix("//") { rest = String(rest.dropFirst(2)) }
		if sipSchemes.contains(scheme) {
			// sip:+12065551234@host;params: the user part only, and only when it is a number
			guard let at = rest.firstIndex(of: "@") else { return [] }
			var user = String(rest[..<at])
			if let semicolon = user.firstIndex(of: ";") { user = String(user[..<semicolon]) }
			user = user.removingPercentEncoding ?? user
			let digitsOnly = user.filter { !"-.() ".contains($0) }
			guard !digitsOnly.isEmpty, digitsOnly.dropFirst(digitsOnly.hasPrefix("+") ? 1 : 0).allSatisfy({ $0.isASCII && $0.isNumber }) else {
				return []
			}
			return [user]
		}
		// the query (sms body, ...) is not part of the recipients
		if let query = rest.firstIndex(of: "?") { rest = String(rest[..<query]) }
		rest = rest.removingPercentEncoding ?? rest
		let recipients = messageSchemes.contains(scheme) ? rest.components(separatedBy: ",") : [rest]
		return recipients.map { recipient in
			// tel:2065551234;ext=12, ;phone-context=...: parameters dropped
			if let semicolon = recipient.firstIndex(of: ";") { return String(recipient[..<semicolon]) }
			return recipient
		}
	}

	// MARK: - Numbers in free text

	private enum Candidate {
		case number(String)
		case reject(Reject)
		/// fewer than 7 digits: an extension, a short code, an extension number after "x", a date part...
		case short
	}

	/// Characters that join the digit groups of one number: "(206) 555-1234", "206.555.1234", "1/206/555/1234"
	private static let joiners: Set<Character> = [" ", ".", "-", "/", "(", ")"]

	/// Digit groups joined by at most 3 joiners make one run; a "+" (one space allowed after it) may lead a run.
	private struct Run {
		var groups: [String] = []
		var plus = false
	}

	private static func runs(in text: String) -> [Run] {
		let chars = Array(text)
		var result: [Run] = []
		var index = 0
		while index < chars.count {
			guard chars[index].isASCII && chars[index].isNumber else {
				index += 1
				continue
			}
			var run = Run()
			// "+1 206", "+ 1 206": the plus belongs to this run
			if index >= 1 && chars[index - 1] == "+" {
				run.plus = true
			} else if index >= 2 && chars[index - 1] == " " && chars[index - 2] == "+" {
				run.plus = true
			}
			while index < chars.count {
				var group = ""
				while index < chars.count && chars[index].isASCII && chars[index].isNumber {
					group.append(chars[index])
					index += 1
				}
				run.groups.append(group)
				var next = index
				while next < chars.count && next - index < 3 && joiners.contains(chars[next]) {
					next += 1
				}
				if next > index && next < chars.count && chars[next].isASCII && chars[next].isNumber {
					index = next
				} else {
					break
				}
			}
			result.append(run)
		}
		return result
	}

	private static func isNanp10(_ digits: [Character]) -> Bool {
		guard digits.count == 10 else { return false }
		return digits[0] >= "2" && digits[3] >= "2"
	}

	private static func classify(_ digits: String, plus: Bool) -> Candidate {
		let chars = Array(digits)
		if chars.count < 7 { return .short }
		if plus && chars.first != "1" { return .reject(.notNorthAmerica) }
		if !plus && digits.hasPrefix("011") && chars.count > 10 { return .reject(.notNorthAmerica) }
		if chars.count == 10 {
			return isNanp10(chars) ? .number("1" + digits) : .reject(.invalidNumber)
		}
		if chars.count == 11 && chars[0] == "1" {
			return isNanp10(Array(chars.dropFirst())) ? .number(digits) : .reject(.invalidNumber)
		}
		if chars.count == 7 && !plus { return .reject(.missingAreaCode) }
		return .reject(.invalidNumber)
	}

	/// The usual shapes of a number written in groups: 206 555 1234, 1 206 555 1234, 206 5551234, 1 2065551234...
	private static let groupShapes: Set<[Int]> = [[10], [11], [3, 3, 4], [1, 3, 3, 4], [3, 7], [1, 3, 7], [6, 4], [1, 10]]

	private static func candidates(in text: String) -> [Candidate] {
		var result: [Candidate] = []
		for run in runs(in: text) {
			let whole = classify(run.groups.joined(), plus: run.plus)
			if case .reject(.invalidNumber) = whole, run.groups.count > 1 {
				// several numbers or a number next to other digits ("12/26 206 555 1234", "206 555 1234 425 555 9876"):
				// numbers written in their usual groups, left to right
				var found: [Candidate] = []
				var start = 0
				while start < run.groups.count {
					var matched = false
					for end in start..<run.groups.count {
						let groups = Array(run.groups[start...end])
						let length = groups.reduce(0) { $0 + $1.count }
						if length > 11 { break }
						guard groupShapes.contains(groups.map { $0.count }) else { continue }
						if case .number(let number) = classify(groups.joined(), plus: run.plus && start == 0) {
							found.append(.number(number))
							start = end + 1
							matched = true
							break
						}
					}
					if !matched { start += 1 }
				}
				result.append(contentsOf: found.isEmpty ? [whole] : found)
			} else {
				result.append(whole)
			}
		}
		return result
	}

	private static func combine(_ candidates: [Candidate]) -> Result {
		var numbers: [String] = []
		var firstReject: Reject?
		for candidate in candidates {
			switch candidate {
			case .number(let number):
				if !numbers.contains(number) { numbers.append(number) }
			case .reject(let reject):
				if firstReject == nil { firstReject = reject }
			case .short:
				break
			}
		}
		if !numbers.isEmpty { return .numbers(numbers) }
		if let firstReject { return .reject(firstReject) }
		return .unchanged
	}
}

/// The title of a group whose subject is only phone numbers (web-made groups read "+1 206-209-8768, +1 206-739-3026"):
/// "(206) 209-8768, (206) 739-3026", without the user's own number. Any other subject is kept as it is.
enum GroupTitle {
	/// - Parameter participantUsernames: the user parts of the room's participants (the user is never one of them).
	///   When some are numbers, a number of the subject that is not among them is the user's own and is left out.
	static func display(subject: String, participantUsernames: [String]) -> String {
		let pieces = GroupTitle.pieces(of: subject)
		guard !pieces.isEmpty else { return subject }
		var numbers: [String] = []
		for piece in pieces {
			guard let number = PhoneNumberEntry.bareNumber(piece.user) else {
				// A subject of addresses ("sips:12067155700@host, sip:101@host") shows each one as a number or its user
				guard pieces.contains(where: { $0.wasAddress }) else { return subject }
				return pieces.map { PhoneNumberEntry.bareNumber($0.user).map(PhoneNumberEntry.display) ?? $0.user }
					.joined(separator: ", ")
			}
			if !numbers.contains(number) { numbers.append(number) }
		}
		let members = participantUsernames.compactMap { PhoneNumberEntry.bareNumber($0) }
		var shown = numbers
		if !members.isEmpty {
			shown = numbers.filter { members.contains($0) }
			if shown.isEmpty { shown = members }
		}
		return shown.map { PhoneNumberEntry.display($0) }.joined(separator: ", ")
	}

	/// The comma (or semicolon) separated parts of a subject. A SIP address part ("sips:12067155700@host;gr=x",
	/// "\"Name\" <sip:101@host>") becomes its user part; its parameters are not split off as parts of their own.
	static func pieces(of subject: String) -> [(user: String, wasAddress: Bool)] {
		var out: [(user: String, wasAddress: Bool)] = []
		for chunk in subject.components(separatedBy: ",") {
			let text = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
			if let user = userOfAddress(text) {
				out.append((user, true))
				continue
			}
			for part in text.components(separatedBy: ";") {
				let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
				if !trimmed.isEmpty { out.append((trimmed, false)) }
			}
		}
		return out
	}

	/// "sips:12067155700@host;gr=x" or "Name <sip:101@host>" -> "12067155700" or "101"; nil when it is not one address.
	static func userOfAddress(_ text: String) -> String? {
		var uri = Substring(text)
		if let open = uri.lastIndex(of: "<"), uri.hasSuffix(">") {
			uri = uri[uri.index(after: open)..<uri.index(before: uri.endIndex)]
		}
		let lower = uri.lowercased()
		guard lower.hasPrefix("sip:") || lower.hasPrefix("sips:"), let colon = uri.firstIndex(of: ":") else { return nil }
		let rest = uri[uri.index(after: colon)...]
		guard let at = rest.firstIndex(of: "@") else { return nil }
		let user = rest[..<at].split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
		let decoded = String(user).removingPercentEncoding ?? String(user)
		return decoded.isEmpty ? nil : decoded
	}
}

/// Who sent the last message of a group, in front of its preview in the conversation list ("(206) 739-3026: hi"):
/// the contact's name when there is one, else the sender's name, else the number as "(206) 739-3026" (the same rule
/// as GroupTitle). An extension or a SIP name is shown as it is.
enum GroupSender {
	static func label(contactName: String?, displayName: String?, username: String?, address: String) -> String {
		if let name = contactName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
			return name
		}
		if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
			if PhoneNumberEntry.bareNumber(name) != nil {
				return PhoneNumberDisplayFormatter.formatForDisplay(name)
			}
			return name
		}
		if let user = username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
			return PhoneNumberDisplayFormatter.formatForDisplay(user)
		}
		return PhoneNumberDisplayFormatter.formatForDisplay(address)
	}
}

/// Text or a link shared to the app from another app: what goes in the New conversation search, and what goes in the
/// message field once the user has picked the conversation: the body when the share is an sms: link that has one,
/// nothing for a bare tel: or sms: link, else the whole shared text (links included). Nothing is sent.
enum SharedText {
	/// The longest text put in the search
	static let maxSearchLength = 300

	struct Compose: Equatable {
		var search: String
		/// For the message field of the conversation the user picks
		var messageText: String?
	}

	private static let messageLink = try! NSRegularExpression(pattern: "(?i)\\b(?:sms|smsto|mms|mmsto):[^\\s]+")
	private static let webLink = try! NSRegularExpression(pattern: "(?i)\\b(?:https?|ftp)://[^\\s]+")
	/// The whole share is one tel:/sms:/... link: who to write to, and the body of an sms: link (not always encoded)
	private static let wholeLink = try! NSRegularExpression(
		pattern: "^(?is)((?:tel|callto|sms|smsto|mms|mmsto):[^\\s?&]+)(?:[?&](.*))?$")

	static func compose(_ raw: String) -> Compose {
		var text = String(raw.prefix(4000))
		let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
		var messageText: String? = whole.isEmpty ? nil : whole
		if let match = wholeLink.firstMatch(in: whole, range: NSRange(whole.startIndex..., in: whole)),
		   let target = Range(match.range(at: 1), in: whole) {
			// sms:+12065551234?body=..., sms:12065551234&body=... (iOS); nothing for a bare tel: or sms: link
			messageText = nil
			if let query = Range(match.range(at: 2), in: whole) {
				for pair in whole[query].split(separator: "&") where pair.lowercased().hasPrefix("body=") {
					let value = String(pair.dropFirst(5))
					let decoded = (value.removingPercentEncoding ?? value).trimmingCharacters(in: .whitespacesAndNewlines)
					if messageText == nil, !decoded.isEmpty { messageText = decoded }
				}
			}
			text = String(whole[target])
		} else {
			// an sms: link inside a longer text: its body is not where numbers are looked for
			let range = NSRange(text.startIndex..., in: text)
			for match in messageLink.matches(in: text, range: range).reversed() {
				guard let r = Range(match.range, in: text) else { continue }
				let link = String(text[r])
				guard let split = link.firstIndex(where: { $0 == "?" || $0 == "&" }) else { continue }
				text.replaceSubrange(r, with: String(link[..<split]))
			}
		}
		// digits in a web link (a page id, a date) are not phone numbers
		let withoutLinks = webLink.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
		if case .numbers(let numbers) = PhoneNumberEntry.parse(withoutLinks) {
			return Compose(search: numbers.map { PhoneNumberEntry.display($0) }.joined(separator: ", "), messageText: messageText)
		}
		let flat = text.components(separatedBy: .newlines)
			.map { $0.trimmingCharacters(in: .whitespaces) }
			.filter { !$0.isEmpty }
			.joined(separator: " ")
		return Compose(search: String(flat.prefix(maxSearchLength)), messageText: messageText)
	}
}

/// @mentions in a group conversation. Pure: addresses as strings, no core.
enum MentionText {

	/// The user part of an address: "sip:9998@pbx.example;transport=tls" -> "9998". A string without "@" is
	/// returned without its scheme.
	static func userPart(_ address: String) -> String {
		var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
		if value.hasPrefix("<") { value.removeFirst() }
		for scheme in ["sips:", "sip:"] where value.lowercased().hasPrefix(scheme) {
			value = String(value.dropFirst(scheme.count))
			break
		}
		let user = value.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? value
		return user.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? user
	}

	/// What a picked participant becomes in the message, after the "@". App users keep their user part, the usual
	/// form that every client links. A US/Canada number becomes "(206) 858-9310": in a texting group the carrier
	/// recipients read the message as it is, and a raw "12068589310" reads as noise.
	static func insertion(address: String) -> String {
		let user = userPart(address)
		let shown = PhoneNumberDisplayFormatter.formatForDisplay(user)
		return shown != user && shown.hasPrefix("(") ? shown : user
	}

	/// A mention of a phone number member at the start of `text`, in the form `insertion` writes ("@(206) 858-9310",
	/// not followed by a digit): the index of that member in `addresses` and the mention's length in characters.
	/// Mentions of app users ("@alice", "@12068589310") are single words and are found word by word instead.
	static func formattedNumberMention(at text: Substring, addresses: [String]) -> (index: Int, length: Int)? {
		guard text.first == "@" else { return nil }
		for (index, address) in addresses.enumerated() {
			let shown = insertion(address: address)
			guard shown.hasPrefix("(") else { continue }
			let token = "@" + shown
			guard text.hasPrefix(token) else { continue }
			if let next = text.dropFirst(token.count).first, next.isNumber { continue }
			return (index, token.count)
		}
		return nil
	}

	/// The message after a keystroke that follows a mention just put in it (`inserted`, which ends with a space):
	/// a space typed there is not doubled. Nil when the keystroke stays as typed.
	static func absorbingSpace(after inserted: String, typed text: String) -> String? {
		return inserted.hasSuffix(" ") && text == inserted + " " ? inserted : nil
	}

	/// The participants the mention picker offers: never our own account, nor any other participant with our own
	/// user part, whatever its domain (the texting bridge's web device of our extension is one).
	static func pickable<T>(_ participants: [T], address: (T) -> String, ownAddresses: [String]) -> [T] {
		let own = Set(ownAddresses.map { userPart($0).lowercased() }.filter { !$0.isEmpty })
		guard !own.isEmpty else { return participants }
		return participants.filter { !own.contains(userPart(address($0)).lowercased()) }
	}
}
