/*
 * Accelerate Networks: voicemail list (see VoicemailService.swift).
 */

import SwiftUI

struct VoicemailListFragment: View {

	@StateObject private var viewModel = VoicemailListViewModel()

	@Binding var isShowVoicemailListFragment: Bool

	@State private var messageToDelete: VoicemailMessage?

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
						withAnimation {
							isShowVoicemailListFragment = false
						}
					}

				Text("voicemail_title")
					.default_text_style_orange_800(styleSize: 16)
					.frame(maxWidth: .infinity, alignment: .leading)
					.padding(.top, 4)
					.lineLimit(1)

				Spacer()

				if viewModel.loading {
					ProgressView()
				}
			}
			.frame(maxWidth: .infinity)
			.frame(height: 50)
			.padding(.horizontal)
			.padding(.bottom, 4)
			.background(.white)

			if let error = viewModel.errorText {
				Text(error)
					.default_text_style_white(styleSize: 14)
					.frame(maxWidth: .infinity, alignment: .leading)
					.padding(10)
					.background(Color.orangeWarning600)
					.accessibilityIdentifier("voicemail_error")
			}

			List {
				ForEach(viewModel.messages) { message in
					row(message)
						.listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
						.listRowBackground(Color.gray100)
						.listRowSeparator(.hidden)
						.swipeActions(edge: .trailing, allowsFullSwipe: false) {
							Button(role: .destructive) {
								messageToDelete = message
							} label: {
								Label(String(localized: "menu_delete_selected_item"), systemImage: "trash")
							}
							Button {
								viewModel.setRead(message, read: !message.read)
							} label: {
								Label(message.read ? String(localized: "voicemail_mark_unread") : String(localized: "voicemail_mark_read"),
									  systemImage: message.read ? "envelope.badge" : "envelope.open")
							}
							.tint(Color.grayMain2c500)
						}
						.swipeActions(edge: .leading) {
							if !message.callerNumber.isEmpty {
								Button {
									viewModel.callBack(message)
								} label: {
									Label(String(localized: "voicemail_call_back"), systemImage: "phone.fill")
								}
								.tint(Color.greenSuccess500)
							}
						}
						.contextMenu {
							if !message.callerNumber.isEmpty {
								Button {
									viewModel.callBack(message)
								} label: {
									Label(String(localized: "voicemail_call_back"), systemImage: "phone")
								}
							}
							Button {
								viewModel.setRead(message, read: !message.read)
							} label: {
								Label(message.read ? String(localized: "voicemail_mark_unread") : String(localized: "voicemail_mark_read"),
									  systemImage: message.read ? "envelope.badge" : "envelope.open")
							}
							Button(role: .destructive) {
								messageToDelete = message
							} label: {
								Label(String(localized: "menu_delete_selected_item"), systemImage: "trash")
							}
						}
				}
			}
			.listStyle(.plain)
			.refreshable {
				viewModel.refresh()
			}
			.overlay(
				VStack {
					if viewModel.messages.isEmpty && !viewModel.loading && viewModel.errorText == nil {
						Spacer()
						Image("voicemail")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.grayMain2c400)
							.frame(width: 60, height: 60)
						Text("voicemail_list_empty")
							.default_text_style_800(styleSize: 16)
						Spacer()
						Spacer()
					}
				}
			)
			.background(Color.gray100)
		}
		.background(Color.gray100)
		.onAppear {
			viewModel.refresh()
		}
		.onDisappear {
			viewModel.close()
		}
		.alert(item: $messageToDelete) { message in
			Alert(
				title: Text("voicemail_delete_title"),
				message: Text(viewModel.title(message)),
				primaryButton: .destructive(Text("menu_delete_selected_item")) {
					viewModel.delete(message)
				},
				secondaryButton: .cancel(Text("dialog_cancel"))
			)
		}
	}

	@ViewBuilder
	func row(_ message: VoicemailMessage) -> some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack(alignment: .center, spacing: 10) {
				Circle()
					.fill(message.read ? Color.clear : Color.orangeMain500)
					.frame(width: 10, height: 10)
					.accessibilityLabel(message.read ? Text("") : Text("voicemail_unread"))

				VStack(alignment: .leading, spacing: 2) {
					Text(viewModel.title(message))
						.default_text_style_700(styleSize: 15)
						.lineLimit(1)
					Text(viewModel.subtitle(message))
						.default_text_style(styleSize: 13)
						.lineLimit(1)
				}
				.frame(maxWidth: .infinity, alignment: .leading)

				if message.hasAudio {
					Button {
						viewModel.togglePlay(message)
					} label: {
						if viewModel.loadingAudioId == message.id {
							ProgressView()
								.frame(width: 32, height: 32)
						} else {
							Image(viewModel.playingId == message.id && viewModel.isPlaying ? "pause-fill" : "play-fill")
								.renderingMode(.template)
								.resizable()
								.foregroundStyle(Color.orangeMain500)
								.frame(width: 32, height: 32)
						}
					}
					.buttonStyle(.borderless)
					.accessibilityIdentifier("voicemail_play_" + message.id)
					.accessibilityLabel(Text(LocalizedStringKey(viewModel.playingId == message.id && viewModel.isPlaying ? "voicemail_pause" : "voicemail_play")))
				}
			}

			if viewModel.playingId == message.id {
				ProgressView(value: viewModel.progress)
					.tint(Color.orangeMain500)
			}

			Text(message.transcription ?? String(localized: "voicemail_no_transcription"))
				.default_text_style_uncolored(styleSize: 14)
				.foregroundStyle(message.transcription == nil ? Color.grayMain2c400 : Color.grayMain2c700)
				.lineLimit(viewModel.expandedId == message.id ? nil : 2)
				.frame(maxWidth: .infinity, alignment: .leading)
		}
		.padding(14)
		.background(.white)
		.clipShape(RoundedRectangle(cornerRadius: 10))
		.shadow(color: .gray.opacity(0.3), radius: 3)
		.contentShape(Rectangle())
		.onTapGesture {
			viewModel.toggleExpanded(message)
			if message.hasAudio && viewModel.playingId != message.id {
				viewModel.togglePlay(message)
			}
		}
		// contain: an identifier on the row must not replace the play button's own
		.accessibilityElement(children: .contain)
		.accessibilityIdentifier("voicemail_row_" + message.id)
	}
}
