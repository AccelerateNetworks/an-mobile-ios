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

final class RingPriorityViewModel: ObservableObject {
	@Published var state: RingPriorityState?
	@Published var loading = false
	@Published var loadError: String?
	@Published var saving = false
	@Published var saveError: String?
	@Published var moreExpanded = false

	var rows: [RingPriorityRow] {
		guard let state else { return [] }
		return RingPriorityRules.rows(ringFirst: state.ringFirst, devices: state.devices)
	}

	var explanation: String {
		guard let state else { return "" }
		return RingPriorityRules.explanation(ringFirst: state.ringFirst, othersAfter: state.othersAfter, devices: state.devices)
	}

	/// Every open reads the server again: another device may have changed the setting.
	func load() {
		loading = true
		loadError = nil
		RingPriorityService.shared.config { config in
			guard let config else {
				DispatchQueue.main.async {
					self.loading = false
					self.loadError = "Couldn't load your devices."
				}
				return
			}
			CoreContext.shared.doOnCoreQueue { core in
				RingPriorityService.shared.sendNameIfNeeded(core: core)
			}
			RingPriorityApi(config: config).get { result in
				DispatchQueue.main.async {
					self.loading = false
					switch result {
					case .success(let state):
						self.state = state
						self.moreExpanded = RingPriorityRules.moreExpanded(ringFirst: state.ringFirst)
					case .failure(let error):
						Log.warn("[RingPriority] Load failed: \(error)")
						self.loadError = error.loadText
					}
				}
			}
		}
	}

	func pick(ringFirst: String) {
		guard let state, state.ringFirst != ringFirst else { return }
		save(ringFirst: ringFirst, othersAfter: state.othersAfter)
	}

	func pick(othersAfter: RingPriorityOthersAfter) {
		guard let state, state.othersAfter != othersAfter else { return }
		save(ringFirst: state.ringFirst, othersAfter: othersAfter)
	}

	/// Saves at once; a second pick waits until the first answer is in (the rows are disabled meanwhile).
	private func save(ringFirst: String, othersAfter: RingPriorityOthersAfter) {
		guard !saving, let previous = state else { return }
		saving = true
		saveError = nil
		state?.ringFirst = ringFirst
		state?.othersAfter = othersAfter
		RingPriorityService.shared.config { config in
			guard let config else {
				DispatchQueue.main.async {
					self.saving = false
					self.state = previous
					self.saveError = RingPriorityError.network.saveText
				}
				return
			}
			RingPriorityApi(config: config).put(ringFirst: ringFirst, othersAfter: othersAfter) { result in
				DispatchQueue.main.async {
					self.saving = false
					switch result {
					case .success(let answer):
						self.state = answer
					case .failure(let error):
						Log.warn("[RingPriority] Save failed: \(error), previous choice restored")
						self.state = previous
						self.saveError = error.saveText
					}
				}
			}
		}
	}
}

struct RingPriorityFragment: View {
	@StateObject private var viewModel = RingPriorityViewModel()

	@Environment(\.dismiss) var dismiss

	var body: some View {
		VStack(spacing: 1) {
			Rectangle()
				.foregroundColor(Color.orangeMain500)
				.edgesIgnoringSafeArea(.top)
				.frame(height: 0)

			HStack {
				Image("caret-left")
					.renderingMode(.template)
					.resizable()
					.foregroundStyle(Color.orangeMain500)
					.frame(width: 25, height: 25, alignment: .leading)
					.padding(.all, 10)
					.padding(.top, 4)
					.padding(.leading, -10)
					.accessibilityLabel(Text("Back"))
					.accessibilityAddTraits(.isButton)
					.onTapGesture {
						dismiss()
					}

				Text(verbatim: "Ring first on")
					.default_text_style_orange_800(styleSize: 16)
					.frame(maxWidth: .infinity, alignment: .leading)
					.padding(.top, 4)
					.lineLimit(1)

				Spacer()
			}
			.frame(maxWidth: .infinity)
			.frame(height: 50)
			.padding(.horizontal)
			.padding(.bottom, 4)
			.background(.white)

			ScrollView {
				VStack(alignment: .leading, spacing: 20) {
					if viewModel.state == nil {
						if viewModel.loading {
							HStack(spacing: 10) {
								ProgressView()
								Text(verbatim: "Loading your devices…")
									.default_text_style(styleSize: 15)
							}
							.accessibilityIdentifier("ring_priority_loading")
						} else if let loadError = viewModel.loadError {
							Text(verbatim: loadError)
								.default_text_style(styleSize: 15)
								.accessibilityIdentifier("ring_priority_load_error")
							Button {
								viewModel.load()
							} label: {
								Text(verbatim: "Try again")
									.default_text_style_orange_800(styleSize: 15)
							}
							.accessibilityIdentifier("ring_priority_retry")
						}
					} else {
						content
					}
				}
				.padding(.vertical, 30)
				.padding(.horizontal, 20)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(.white)
				.cornerRadius(15)
				.padding(.horizontal, 20)
				.padding(.top, 10)
			}
			.background(Color.gray100)
		}
		.navigationTitle("")
		.navigationBarHidden(true)
		.onAppear {
			viewModel.load()
		}
	}

	@ViewBuilder
	private var content: some View {
		let rows = viewModel.rows
		let selected = viewModel.state?.ringFirst ?? "all"
		let mainRows = rows.filter { $0.section == "main" }
		let moreRows = rows.filter { $0.section == "more" }

		VStack(alignment: .leading, spacing: 14) {
			ForEach(mainRows, id: \.value) { row in
				radioRow(row, selected: selected)
			}

			if !moreRows.isEmpty {
				Button {
					withAnimation { viewModel.moreExpanded.toggle() }
				} label: {
					HStack {
						Text(verbatim: "More options")
							.default_text_style_700(styleSize: 15)
							.frame(maxWidth: .infinity, alignment: .leading)
						Image(viewModel.moreExpanded ? "caret-up" : "caret-down")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.grayMain2c600)
							.frame(width: 20, height: 20)
					}
				}
				.accessibilityIdentifier("ring_priority_more_options")
				if viewModel.moreExpanded {
					ForEach(moreRows, id: \.value) { row in
						radioRow(row, selected: selected)
					}
				}
			}
		}

		let delayEnabled = RingPriorityRules.delayEnabled(ringFirst: selected)
		VStack(alignment: .leading, spacing: 14) {
			Text(verbatim: "Other devices ring after")
				.default_text_style_800(styleSize: 16)
			ForEach(RingPriorityOthersAfter.all, id: \.label) { option in
				Button {
					viewModel.pick(othersAfter: option)
				} label: {
					HStack(spacing: 10) {
						Image(viewModel.state?.othersAfter == option ? "radio-button-fill" : "radio-button")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.orangeMain500)
							.frame(width: 22, height: 22)
						Text(verbatim: option.label)
							.default_text_style(styleSize: 15)
							.frame(maxWidth: .infinity, alignment: .leading)
					}
				}
				.disabled(!delayEnabled || viewModel.saving)
				.opacity(delayEnabled ? 1 : 0.4)
			}
		}
		.padding(.top, 10)

		Text(verbatim: viewModel.explanation)
			.foregroundColor(Color.grayMain2c500)
			.default_text_style(styleSize: 14)
			.fixedSize(horizontal: false, vertical: true)
			.accessibilityIdentifier("ring_priority_explanation")

		if viewModel.saving {
			Text(verbatim: "Saving…")
				.foregroundColor(Color.grayMain2c500)
				.default_text_style(styleSize: 14)
		}
		if let saveError = viewModel.saveError {
			Text(verbatim: saveError)
				.foregroundColor(Color.redDanger500)
				.default_text_style(styleSize: 14)
				.fixedSize(horizontal: false, vertical: true)
				.accessibilityIdentifier("ring_priority_save_error")
		}
	}

	private func radioRow(_ row: RingPriorityRow, selected: String) -> some View {
		Button {
			viewModel.pick(ringFirst: row.value)
		} label: {
			HStack(spacing: 10) {
				Image(row.value.lowercased() == selected.lowercased() ? "radio-button-fill" : "radio-button")
					.renderingMode(.template)
					.resizable()
					.foregroundStyle(Color.orangeMain500)
					.frame(width: 22, height: 22)
				VStack(alignment: .leading, spacing: 2) {
					Text(verbatim: row.label)
						.default_text_style(styleSize: 15)
						.frame(maxWidth: .infinity, alignment: .leading)
					if !row.secondary.isEmpty {
						Text(verbatim: row.secondary)
							.foregroundColor(Color.grayMain2c500)
							.default_text_style(styleSize: 13)
					}
				}
			}
		}
		.disabled(viewModel.saving)
		.accessibilityIdentifier("ring_priority_row_" + row.label)
	}
}
