/*
 * Copyright (c) 2010-2023 Belledonne Communications SARL.
 *
 * This file is part of linphone-iphone
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import SwiftUI
import UniformTypeIdentifiers
import linphonesw

// swiftlint:disable type_body_length
struct DialerBottomSheet: View {
	
	@Environment(\.dismiss) var dismiss
	
	private var idiom: UIUserInterfaceIdiom { UIDevice.current.userInterfaceIdiom }
	
	@ObservedObject private var magicSearch = MagicSearchSingleton.shared
	@ObservedObject var contactsManager = ContactsManager.shared
	@ObservedObject private var telecomManager = TelecomManager.shared
	
	@ObservedObject var startCallViewModel: StartCallViewModel
	@ObservedObject var callViewModel: CallViewModel
	
	@State private var orientation = UIDevice.current.orientation
	
	@State var dialerField = ""
	
	@Binding var isShowStartCallFragment: Bool
	@Binding var showingDialer: Bool
	
	@Binding var transferAddress: Address?
	@Binding var isShowTransferPopup: Bool
	
	let currentCall: Call?
	
	var body: some View {
		VStack(alignment: .center, spacing: 0) {
			VStack(alignment: .center, spacing: 0) {
				if idiom != .pad && (orientation == .landscapeLeft
									 || orientation == .landscapeRight
									 || UIScreen.main.bounds.size.width > UIScreen.main.bounds.size.height) {
					Spacer()
					HStack {
						Spacer()
						Button("dialog_close") {
							showingDialer.toggle()
							dismiss()
						}
					}
					.padding(.trailing)
				} else {
					Capsule()
						.fill(currentCall != nil ? .white : Color.grayMain2c300)
						.frame(width: 75, height: 5)
						.padding(15)
				}
				
				if currentCall != nil {
					HStack {
						Text(dialerField)
							.foregroundStyle(currentCall != nil ? .white : Color.grayMain2c600)
							.default_text_style(styleSize: 25)
							.frame(maxWidth: .infinity)
							.padding(.horizontal, 10)
							.lineLimit(1)
							.truncationMode(.head)
						
						Button {
							dialerField = String(dialerField.dropLast())
						} label: {
							Image("backspace-fill")
								.renderingMode(.template)
								.resizable()
								.foregroundStyle(currentCall != nil ? .white : Color.grayMain2c500)
								.frame(width: 32, height: 32)
								.accessibilityLabel(Text("Delete digit"))
							
						}
						.frame(width: 100, height: 60)
					}
					.padding(.horizontal, 20)
					.padding(.top, 10)
					.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
					
					Spacer()
				} else {
					Spacer()
				}
				
				keypadRow(("1", ""), ("2", "ABC"), ("3", "DEF"))
					.padding(.horizontal, 60)
					.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
				
				keypadRow(("4", "GHI"), ("5", "JKL"), ("6", "MNO"))
					.padding(.horizontal, 60)
					.padding(.top, 10)
					.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
				
				keypadRow(("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"))
					.padding(.horizontal, 60)
					.padding(.top, 10)
					.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
				
				HStack {
					digitButton("*")
					
					Spacer()
					
					if currentCall == nil {
						Button {
						} label: {
							// Touch and hold 0 for +, so the + sits where the letters go
							DialerKeyLabel(digit: "0", letters: "+", inCall: false)
						}
						.simultaneousGesture(
							LongPressGesture()
								.onEnded { _ in
									startCallViewModel.searchField += "+"
								}
						)
						.highPriorityGesture(
							TapGesture()
								.onEnded { _ in
									startCallViewModel.searchField += "0"
								}
						)
					} else {
						digitButton("0")
					}
					
					Spacer()
					
					digitButton("#")
				}
				.padding(.horizontal, 60)
				.padding(.top, 10)
				.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
				
				if currentCall == nil {
					HStack {
						HStack {
							
						}
						.frame(width: 100, height: 60)
						
						Spacer()
						
						Button {
							switch RedialHelper.onCallButtonPressed(currentInput: startCallViewModel.searchField, lastManuallyDialedNumber: AppServices.corePreferences.lastManuallyDialedNumber) {
							case .displayLastDialedNumber(let number):
								startCallViewModel.searchField = number
							case .doNothing:
								break
							case .call:
								if callViewModel.isTransferInsteadCall {
									CoreContext.shared.doOnCoreQueue { core in
										if let transferAddressTmp = LinphoneUtils.interpretUrl(core: core, url: startCallViewModel.searchField) {
											DispatchQueue.main.async {
												showingDialer = false
												self.transferAddress = transferAddressTmp
												self.isShowTransferPopup = true
											}
										}
									}
								} else {
									showingDialer = false

									magicSearch.currentFilter = ""

									magicSearch.searchForContacts()

									if callViewModel.isTransferInsteadCall == true {
										callViewModel.isTransferInsteadCall = false
									}

										callViewModel.resetCallView()

									withAnimation {
										isShowStartCallFragment.toggle()
										startCallViewModel.interpretAndStartCall()
									}

									startCallViewModel.searchField = ""
								}
							}
						} label: {
							Image("phone")
								.renderingMode(.template)
								.resizable()
								.foregroundStyle(.white)
								.frame(width: 32, height: 32)
								.accessibilityLabel(Text(String(localized: "contact_call_action")))
							
						}
						.frame(width: 100, height: 60)
						.background(Color.greenSuccess500)
						.cornerRadius(40)
						.shadow(color: .black.opacity(0.2), radius: 4)
						
						Spacer()
						
						Button {
							startCallViewModel.searchField = String(startCallViewModel.searchField.dropLast())
						} label: {
							Image("backspace-fill")
								.resizable()
								.frame(width: 32, height: 32)
								.accessibilityLabel(Text("Delete digit"))
							
						}
						.frame(width: 100, height: 60)
					}
					.padding(.horizontal, 60)
					.padding(.top, 20)
					.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
				}
				
				Spacer()
			}
			.frame(maxWidth: .infinity)
			.frame(maxHeight: .infinity)
		}
		.background(currentCall != nil ? Color.gray600.opacity(0.9) : Color.gray100.opacity(0.5))
		.frame(maxWidth: .infinity)
		.frame(maxHeight: .infinity)
		.onRotate { newOrientation in
			orientation = newOrientation
		}
	}
	
	/// Half the screen as before, or taller when a bigger text size makes the keys grow
	/// (and on short phones), so all five rows and the call button stay inside the sheet.
	@available(iOS 16.0, *)
	static var sheetDetent: PresentationDetent { .custom(DialerSheetDetent.self) }
	
	@available(iOS 16.0, *)
	private struct DialerSheetDetent: CustomPresentationDetent {
		static func height(in context: Context) -> CGFloat? {
			let keyHeight = DialerKeyLabel.keyHeight(textScale: UIFontMetrics(forTextStyle: .body).scaledValue(for: 1))
			// grabber + 5 rows and their gaps + call button row + bottom margin
			let content = 35 + 5 * keyHeight + 40 + 80 + 20
			return min(context.maxDetentValue, max(context.maxDetentValue / 2, content))
		}
	}
	
	private func keypadRow(_ first: (String, String), _ second: (String, String), _ third: (String, String)) -> some View {
		HStack {
			digitButton(first.0, letters: first.1)
			Spacer()
			digitButton(second.0, letters: second.1)
			Spacer()
			digitButton(third.0, letters: third.1)
		}
	}
	
	private func digitButton(_ digit: String, letters: String = "") -> some View {
		Button {
			if currentCall != nil {
				let dtmf = (digit.cString(using: String.Encoding.utf8)?[0])!
				self.sendDtmf(dtmf: dtmf)
				dialerField += digit
			} else {
				startCallViewModel.searchField += digit
			}
		} label: {
			DialerKeyLabel(digit: digit, letters: letters, inCall: currentCall != nil)
		}
	}
	
	func sendDtmf(dtmf: CChar) {
		CoreContext.shared.doOnCoreQueue { core in
			guard let call = self.currentCall, call.state == .StreamsRunning else {
				Log.warn("Cannot send DTMF: call not active")
				return
			}
			
			do {
				try call.sendDtmf(dtmf: dtmf)
				core.playDtmf(dtmf: dtmf, durationMs: 200)
			} catch {
				Log.error("Cannot send DTMF \(dtmf) to call \(call.callLog?.callId ?? ""): \(error)")
			}
		}
	}
}

// swiftlint:enable type_body_length

/// One keypad key: the digit with its phone letters (or the + on 0) underneath, sized for
/// older eyes. Grows with the text size setting, capped so all rows still fit the sheet on an
/// iPhone SE. Keys without letters keep the empty line so every row shares one baseline.
struct DialerKeyLabel: View {
	let digit: String
	var letters: String = ""
	let inCall: Bool
	
	@ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
	
	private var digitSize: CGFloat { Self.digitSize(textScale: textScale) }
	private var lettersSize: CGFloat { Self.lettersSize(textScale: textScale) }
	
	static let defaultKeyHeight: CGFloat = 60
	
	/// Short phones (iPhone SE) get half the growth so the keypad still fits under the number
	private static var growth: CGFloat { UIScreen.main.bounds.height < 700 ? 0.5 : 1 }
	
	static func digitSize(textScale: CGFloat) -> CGFloat { 32 * (1 + (min(max(textScale, 1), 1.3) - 1) * growth) }
	static func lettersSize(textScale: CGFloat) -> CGFloat { 14 * (1 + (min(max(textScale, 1), 1.5) - 1) * growth) }
	
	static func keyHeight(textScale: CGFloat) -> CGFloat {
		max(defaultKeyHeight, digitSize(textScale: textScale) * 1.1 + lettersSize(textScale: textScale) * 1.2 + 8)
	}
	
	var body: some View {
		VStack(spacing: 0) {
			Text(verbatim: digit)
				.font(.custom("NotoSans-Regular", fixedSize: digitSize))
				.fixedSize(horizontal: false, vertical: true)
				.frame(height: digitSize * 1.1)
			Text(verbatim: letters.isEmpty ? " " : letters)
				.font(.custom(letters == "+" ? "NotoSans-Medium" : "NotoSans-SemiBold", fixedSize: letters == "+" ? lettersSize * 1.15 : lettersSize))
				.tracking(letters == "+" ? 0 : lettersSize * 0.1)
				.fixedSize(horizontal: false, vertical: true)
				.frame(height: lettersSize * 1.2)
				.accessibilityHidden(true)
		}
		.lineLimit(1)
		.minimumScaleFactor(0.8)
		.foregroundStyle(inCall ? Color.white : Color.grayMain2c600)
		.padding(.vertical, 4)
		.frame(width: 100)
		.frame(minHeight: Self.defaultKeyHeight)
		.background(inCall ? Color.gray500 : .white)
		.cornerRadius(40)
		.shadow(color: .black.opacity(0.2), radius: 4)
		.accessibilityElement(children: .ignore)
		.accessibilityLabel(Text(verbatim: digit))
	}
}
