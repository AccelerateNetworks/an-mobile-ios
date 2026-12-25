/*
 * Accelerate Networks: call recording and transcript from the PBX history API (see HistorySync.swift).
 * A call history row whose CallLog.refKey (the PBX call id) has a server recording or transcript shows
 * HistoryRecordingButton; tapping it opens HistoryRecordingSheet, which downloads and plays the recording
 * (like the voicemail list) and shows the transcript.
 */

import SwiftUI
import AVFoundation

/// The recording icon for one call, or nothing when the PBX has neither a recording nor a transcript.
struct HistoryRecordingButton: View {
	@ObservedObject private var store = HistoryRecordingStore.shared

	let refKey: String
	let title: String
	var size: CGFloat = 22

	@State private var showSheet = false

	var body: some View {
		if let flags = store.flags(for: refKey), flags.hasMedia {
			Image(flags.recording ? "waveform" : "file-text")
				.renderingMode(.template)
				.resizable()
				.frame(width: size, height: size)
				.foregroundStyle(Color.orangeMain500)
				.padding(.all, 8)
				.contentShape(Rectangle())
				.accessibilityLabel(Text(flags.recording ? "history_recording_play" : "history_recording_transcript"))
				.accessibilityAddTraits(.isButton)
				.accessibilityIdentifier("history_recording_button")
				.highPriorityGesture(
					TapGesture().onEnded { _ in
						showSheet = true
					}
				)
				.sheet(isPresented: $showSheet) {
					HistoryRecordingSheet(refKey: refKey, title: title, flags: flags)
				}
		}
	}
}

final class HistoryRecordingViewModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
	@Published var loadingAudio = false
	@Published var loadingTranscript = false
	@Published var playing = false
	@Published var progress: Double = 0
	@Published var transcript: String?
	@Published var errorText: String?

	private var player: AVAudioPlayer?
	private var timer: Timer?

	private static func text(for error: HistorySync.MediaError) -> String {
		switch error {
		case .unsupportedFormat: return String(localized: "history_recording_unsupported_format")
		case .unauthorized, .forbidden: return String(localized: "history_recording_not_allowed")
		case .notFound: return String(localized: "history_recording_not_found")
		default: return String(localized: "voicemail_error_network")
		}
	}

	func loadTranscript(refKey: String) {
		loadingTranscript = true
		HistorySync.shared.transcript(id: refKey) { result in
			DispatchQueue.main.async {
				self.loadingTranscript = false
				switch result {
				case .success(let text):
					self.transcript = text
				case .failure(.notFound):
					self.transcript = nil
				case .failure(let error):
					self.errorText = HistoryRecordingViewModel.text(for: error)
				}
			}
		}
	}

	func togglePlay(refKey: String) {
		if let player {
			if player.isPlaying {
				player.pause()
				stopTimer()
			} else {
				player.play()
				startTimer()
			}
			playing = player.isPlaying
			return
		}
		loadingAudio = true
		errorText = nil
		HistorySync.shared.recording(id: refKey) { result in
			DispatchQueue.main.async {
				self.loadingAudio = false
				switch result {
				case .success(let url):
					do {
						// Never take over the audio session during a call
						if !TelecomManager.shared.callInProgress {
							try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
							try AVAudioSession.sharedInstance().setActive(true)
						}
						let player = try AVAudioPlayer(contentsOf: url)
						player.delegate = self
						player.play()
						self.player = player
						self.playing = true
						self.progress = 0
						self.startTimer()
					} catch {
						self.errorText = String(localized: "voicemail_error_audio")
					}
				case .failure(let error):
					self.errorText = HistoryRecordingViewModel.text(for: error)
				}
			}
		}
	}

	private func startTimer() {
		timer?.invalidate()
		timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
			guard let self, let player = self.player, player.duration > 0 else { return }
			self.progress = player.currentTime / player.duration
		}
	}

	private func stopTimer() {
		timer?.invalidate()
		timer = nil
	}

	func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
		DispatchQueue.main.async {
			self.stopTimer()
			self.progress = 1
			self.playing = false
		}
	}

	func close() {
		stopTimer()
		player?.stop()
		player = nil
		playing = false
		if !TelecomManager.shared.callInProgress {
			try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
		}
		HistorySync.clearRecordingCache()
	}
}

struct HistoryRecordingSheet: View {
	@StateObject private var viewModel = HistoryRecordingViewModel()
	@Environment(\.dismiss) private var dismiss

	let refKey: String
	let title: String
	let flags: HistoryRecordingStore.Flags

	var body: some View {
		VStack(alignment: .leading, spacing: 16) {
			HStack {
				Text(title)
					.default_text_style_orange_800(styleSize: 16)
					.lineLimit(1)
				Spacer()
				Button {
					dismiss()
				} label: {
					Image("x")
						.renderingMode(.template)
						.resizable()
						.frame(width: 20, height: 20)
						.foregroundStyle(Color.grayMain2c600)
				}
				.accessibilityLabel(Text("dialog_close"))
			}

			if flags.recording {
				HStack(spacing: 12) {
					Button {
						viewModel.togglePlay(refKey: refKey)
					} label: {
						ZStack {
							if viewModel.loadingAudio {
								ProgressView()
							} else {
								Image(viewModel.playing ? "pause-fill" : "play-fill")
									.renderingMode(.template)
									.resizable()
									.frame(width: 22, height: 22)
									.foregroundStyle(.white)
							}
						}
						.frame(width: 44, height: 44)
						.background(Color.orangeMain500)
						.clipShape(Circle())
					}
					.accessibilityLabel(Text(viewModel.playing ? "voicemail_pause" : "history_recording_play"))
					.accessibilityIdentifier("history_recording_play")

					ProgressView(value: viewModel.progress)
						.tint(Color.orangeMain500)
				}
			}

			if let error = viewModel.errorText {
				Text(error)
					.default_text_style_white(styleSize: 14)
					.frame(maxWidth: .infinity, alignment: .leading)
					.padding(10)
					.background(Color.orangeWarning600)
					.clipShape(RoundedRectangle(cornerRadius: 6))
					.accessibilityIdentifier("history_recording_error")
			}

			if flags.transcript {
				Text("history_recording_transcript")
					.default_text_style_700(styleSize: 14)
				ScrollView {
					if viewModel.loadingTranscript {
						ProgressView()
					} else {
						Text(viewModel.transcript ?? String(localized: "voicemail_no_transcription"))
							.default_text_style(styleSize: 14)
							.frame(maxWidth: .infinity, alignment: .leading)
							.textSelection(.enabled)
							.accessibilityIdentifier("history_recording_transcript_text")
					}
				}
			}

			Spacer()
		}
		.padding(20)
		.onAppear {
			if flags.transcript {
				viewModel.loadTranscript(refKey: refKey)
			}
		}
		.onDisappear {
			viewModel.close()
		}
	}
}
