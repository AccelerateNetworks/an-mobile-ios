/*
 * Copyright (c) 2026 Accelerate Networks.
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

/// The "Call assist" button on the call screen.
struct CallAssistEntryButton: View {
	@ObservedObject var assist = CallAssistManager.shared

	var body: some View {
		Button {
			assist.start()
		} label: {
			HStack(spacing: 6) {
				Image(systemName: "captions.bubble")
				Text("Call assist")
			}
			.font(.system(size: 15, weight: .semibold))
			.foregroundStyle(.white)
			.padding(.horizontal, 16)
			.padding(.vertical, 8)
			.background(Color.white.opacity(0.18))
			.clipShape(Capsule())
		}
		.accessibilityHint(Text("Live captions, menu buttons and Hold For Me"))
	}
}

/// Live captions, menu options as buttons, and Hold For Me, for the call it was started on.
struct CallAssistPanel: View {
	@ObservedObject var assist = CallAssistManager.shared
	@EnvironmentObject private var callViewModel: CallViewModel
	@State private var showTestAlert = false
	@State private var testAlertArmed = false

	private let columns = [GridItem(.adaptive(minimum: 130), spacing: 8)]

	var body: some View {
		let state = assist.state
		VStack(alignment: .leading, spacing: 12) {
			header

			switch state.phase {
			case .starting:
				HStack(spacing: 8) {
					ProgressView().tint(.white)
					Text("Starting\u{2026}").foregroundStyle(.white.opacity(0.8))
				}
			case .unavailable:
				Text("Call assist isn't available on this call")
					.foregroundStyle(.white)
					.font(.system(size: 15))
			case .idle:
				// Call assist stopped behind an alert (Hold For Me failed): the alert stays until it is seen.
				if let alert = state.alert {
					alertBanner(alert, state: state)
				}
			case .active:
				if let alert = state.alert {
					alertBanner(alert, state: state)
				}
				captions(state)
				if !state.menu.isEmpty {
					menuButtons(state)
				} else if !state.menuAhead.isEmpty {
					menuAheadButtons(state)
				}
				if let wait = state.usualWait {
					Text(wait)
						.font(.system(size: 13))
						.foregroundStyle(.white.opacity(0.7))
				}
				holdForMeRow(state)
			}

			if showTestAlert {
				Button {
					testAlertArmed = true
					assist.testAlert(after: 15)
				} label: {
					Text(testAlertArmed ? "Test alert armed: lock the phone now (15 s)" : "Test the alert in 15 s")
						.underline()
						.font(.system(size: 13))
						.foregroundStyle(.white.opacity(0.8))
				}
			}
		}
		.padding(14)
		.frame(maxWidth: 520, alignment: .leading)
		.background(Color.black.opacity(0.45))
		.clipShape(RoundedRectangle(cornerRadius: 16))
		.padding(.horizontal, 16)
	}

	private var header: some View {
		HStack {
			Text("Call assist")
				.font(.system(size: 16, weight: .bold))
				.foregroundStyle(.white)
				.onLongPressGesture(minimumDuration: 1.0) {
					showTestAlert.toggle()
					testAlertArmed = false
				}
			Spacer()
			Button {
				assist.stop()
			} label: {
				Image(systemName: "xmark")
					.font(.system(size: 15, weight: .semibold))
					.foregroundStyle(.white)
					.frame(width: 32, height: 32)
			}
			.accessibilityLabel(Text("Close call assist"))
		}
	}

	private func alertBanner(_ alert: CallAssistAlertKind, state: CallAssistState) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			Text(alert.title)
				.font(.system(size: 20, weight: .bold))
				.foregroundStyle(.white)
			if alert == .person, let text = state.personText, !text.isEmpty {
				Text("\u{201C}\(text)\u{201D}")
					.font(.system(size: 15))
					.foregroundStyle(.white)
			} else if alert != .person {
				Text(alert.body)
					.font(.system(size: 15))
					.foregroundStyle(.white)
			}
			HStack(spacing: 10) {
				if alert == .person && callViewModel.micMutted {
					Button {
						assist.acknowledgeAlert()
						callViewModel.toggleMuteMicrophone()
					} label: {
						Text("Unmute and talk")
							.font(.system(size: 15, weight: .semibold))
							.foregroundStyle(.white)
							.padding(.horizontal, 14)
							.padding(.vertical, 8)
							.background(Color.green.opacity(0.8))
							.clipShape(Capsule())
					}
				}
				Button {
					assist.acknowledgeAlert()
				} label: {
					Text("OK")
						.font(.system(size: 15, weight: .semibold))
						.foregroundStyle(.white)
						.padding(.horizontal, 14)
						.padding(.vertical, 8)
						.background(Color.white.opacity(0.2))
						.clipShape(Capsule())
				}
			}
		}
		.padding(10)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(alert == .person ? Color.green.opacity(0.35) : Color.red.opacity(0.35))
		.clipShape(RoundedRectangle(cornerRadius: 12))
	}

	private func captions(_ state: CallAssistState) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			if state.lines.isEmpty {
				Text("Listening\u{2026}")
					.font(.system(size: 15))
					.foregroundStyle(.white.opacity(0.6))
			} else {
				ForEach(state.lines) { line in
					Text(line.text)
						.font(.system(size: 16))
						.foregroundStyle(line.open ? Color.white.opacity(0.75) : Color.white)
						.lineLimit(3)
						.frame(maxWidth: .infinity, alignment: .leading)
				}
			}
		}
		.accessibilityElement(children: .combine)
		.accessibilityLabel(Text("Captions"))
	}

	private func menuButtons(_ state: CallAssistState) -> some View {
		let greyed = state.pressedDigit != nil
		return LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
			ForEach(state.menu) { option in
				Button {
					assist.press(option)
				} label: {
					HStack(spacing: 6) {
						Text(option.digit)
							.font(.system(size: 17, weight: .bold))
						Text(option.label)
							.font(.system(size: 15))
							.lineLimit(2)
							.multilineTextAlignment(.leading)
						Spacer(minLength: 0)
					}
					.foregroundStyle(.white)
					.padding(.horizontal, 12)
					.padding(.vertical, 10)
					.frame(maxWidth: .infinity, minHeight: 44)
					.background(state.pressedDigit == option.digit ? Color.orangeMain500 : Color.white.opacity(greyed ? 0.08 : 0.2))
					.clipShape(RoundedRectangle(cornerRadius: 10))
				}
				.disabled(greyed || option.dtmf == nil)
				.accessibilityLabel(Text("Press \(option.digit), \(option.label)"))
			}
		}
	}

	/// Remembered options, dimmed and not pressable until the menu is heard on this call.
	private func menuAheadButtons(_ state: CallAssistState) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			Text("Coming up")
				.font(.system(size: 13, weight: .semibold))
				.foregroundStyle(.white.opacity(0.6))
			LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
				ForEach(state.menuAhead) { option in
					HStack(spacing: 6) {
						Text(option.digit)
							.font(.system(size: 17, weight: .bold))
						Text(option.label)
							.font(.system(size: 15))
							.lineLimit(2)
							.multilineTextAlignment(.leading)
						Spacer(minLength: 0)
					}
					.foregroundStyle(.white.opacity(0.45))
					.padding(.horizontal, 12)
					.padding(.vertical, 10)
					.frame(maxWidth: .infinity, minHeight: 44)
					.overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
					.accessibilityLabel(Text("Coming up: \(option.digit), \(option.label)"))
				}
			}
		}
	}

	private func holdForMeRow(_ state: CallAssistState) -> some View {
		VStack(alignment: .leading, spacing: 4) {
			Toggle(isOn: Binding(get: { state.holdForMe }, set: { assist.setHoldForMe($0) })) {
				VStack(alignment: .leading, spacing: 2) {
					Text("Hold For Me")
						.font(.system(size: 16, weight: .semibold))
						.foregroundStyle(.white)
					if let hold = state.holdState {
						Text(hold.label)
							.font(.system(size: 14, weight: hold == .person ? .bold : .regular))
							.foregroundStyle(hold == .person ? Color.green : (hold == .failed ? Color.red : .white.opacity(0.8)))
					}
				}
			}
			.tint(Color.orangeMain500)
			.disabled(state.phase != .active)
			if let note = state.holdNote {
				Text(note)
					.font(.system(size: 13))
					.foregroundStyle(.white.opacity(0.7))
			}
			if state.holdForMe {
				Text("Mute and put the call on speaker. You'll get an alert when a person picks up.")
					.font(.system(size: 13))
					.foregroundStyle(.white.opacity(0.7))
			}
		}
	}
}
