/*
 * Copyright (c) 2010-2024 Belledonne Communications SARL.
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
import linphonesw
import UniformTypeIdentifiers

struct SideMenuAccountRow: View {
	@ObservedObject var contactsManager = ContactsManager.shared
	@ObservedObject var sharedMainViewModel = SharedMainViewModel.shared
	
	@ObservedObject var model: AccountModel
	@EnvironmentObject var accountProfileViewModel: AccountProfileViewModel
	
	@State private var navigateToOption = false
	@Binding var isOpen: Bool
	@Binding var isShowAccountProfileFragment: Bool
	var isShowVoicemailListFragment: Binding<Bool> = .constant(false)
	
	private let avatarSize = 45.0

	/// The app's own voicemail subscription reports to the core, not to the account, so the default account's count
	/// is the shared one; other accounts keep their own MWI count.
	private var voicemailCount: Int {
		model.isDefaultAccount ? sharedMainViewModel.voicemailNewCount : model.voicemailCount
	}

	/// The voicemail count and icon open the Voicemail screen where the device has it (default account), else call
	/// the voicemail number as before.
	private func openVoicemail() {
		if sharedMainViewModel.voicemailApiConfigured && model.isDefaultAccount {
			withAnimation {
				isOpen = false
				isShowVoicemailListFragment.wrappedValue = true
			}
		} else {
			model.callVoicemailUri()
		}
	}
	
	var body: some View {
		HStack {
			AsyncImage(url: model.imagePathAvatar) { image in
				switch image {
				case .empty:
					ProgressView()
						.frame(width: avatarSize, height: avatarSize)
				case .success(let image):
					image
						.resizable()
						.aspectRatio(contentMode: .fill)
						.frame(width: avatarSize, height: avatarSize)
						.clipShape(Circle())
				case .failure:
					Image(uiImage: contactsManager.textToImage(
						firstName: model.avatarModel?.name ?? "",
						lastName: ""))
					.resizable()
					.frame(width: avatarSize, height: avatarSize)
					.clipShape(Circle())
				@unknown default:
					EmptyView()
				}
			}
			.padding(.leading, 6)
			
			VStack {
				Text(model.displayName)
					.default_text_style_grey_400(styleSize: 14)
					.lineLimit(1)
					.frame(maxWidth: .infinity, alignment: .leading)
				
				VStack {
					Text(model.humanReadableRegistrationState)
						.default_text_style_uncolored(styleSize: 12)
						.foregroundStyle(model.registrationStateAssociatedTextColor)
						.onChange(of: model.registrationStateAssociatedUIColor) { _ in
							accountProfileViewModel.accountError = CoreContext.shared.accounts.contains {
								($0.registrationState == .Cleared && $0.isDefaultAccount && UIApplication.shared.applicationState == .active) ||
								$0.registrationState == .Failed
							}
						}
				}
				.padding(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
				.background(model.registrationStateAssociatedBackgroundColor)
				.cornerRadius(12)
				.frame(height: 20)
				.frame(maxWidth: .infinity, alignment: .leading)
				.onTapGesture {
					model.refreshRegiter()
				}
				
				// Do not disturb (#22) applies to every account, so each row shows it.
				if sharedMainViewModel.doNotDisturb {
					Text("drawer_menu_do_not_disturb")
						.default_text_style_uncolored(styleSize: 12)
						.foregroundStyle(Color.grayMain2c500)
						.lineLimit(1)
						.frame(maxWidth: .infinity, alignment: .leading)
						.padding(.leading, 8)
				}
			}
			.padding(.leading, 4)
			
			Spacer()
			
			HStack {
				if voicemailCount > 0 {
					Button {
						openVoicemail()
					} label: {
						ZStack(alignment: .top) {
							VStack {
								Spacer()
								
								Image("voicemail")
									.renderingMode(.template)
									.resizable()
									.foregroundStyle(Color.grayMain2c500)
									.frame(width: 22, height: 22)
								
								Spacer()
							}
							
							Text(String(voicemailCount))
								.foregroundStyle(Color.redDanger500)
								.default_text_style_600(styleSize: 12)
								.lineLimit(1)
								.frame(maxWidth: .infinity, alignment: .trailing)
								.padding(.top, 1)
						}
						.frame(width: 30, height: 30)
						.accessibilityLabel(Text(sharedMainViewModel.voicemailApiConfigured && model.isDefaultAccount ? "Voicemail" : "Call voicemail"))
					}
					.highPriorityGesture(
						TapGesture().onEnded {
							openVoicemail()
						}
					)
				}
				
				if model.notificationsCount > 0 && !AppServices.corePreferences.disableChatFeature {
					VStack {
						Text(String(model.notificationsCount))
							.foregroundStyle(.white)
							.default_text_style(styleSize: 12)
							.lineLimit(1)
							.frame(width: 20, height: 20)
							.background(Color.redDanger500)
							.cornerRadius(50)
					}
					.frame(width: 30, height: 30)
					.padding(.trailing, -8)
				}
				
				Button {
					accountProfileViewModel.accountModelIndex = CoreContext.shared.accounts.firstIndex(where: {$0.displayName == model.displayName})
					withAnimation {
						isOpen = false
						isShowAccountProfileFragment = true
					}
				} label: {
					Image("user-circle-gear")
						.renderingMode(.template)
						.resizable()
						.foregroundColor(Color.grayMain2c600)
						.scaledToFit()
						.frame(height: 25)
						.accessibilityLabel(Text("Account settings"))
				}
				.frame(width: 30, height: 30)
				.onTapGesture {
					accountProfileViewModel.accountModelIndex = CoreContext.shared.accounts.firstIndex(where: {$0.displayName == model.displayName})
					withAnimation {
						isOpen = false
						isShowAccountProfileFragment = true
					}
				}
			}
			.frame(alignment: .trailing)
			.padding(.top, 12)
			.padding(.bottom, 12)
		}
		.frame(height: 61)
		.padding(.horizontal, 16)
		.background(model.isDefaultAccount ? Color.grayMain2c100 : .white)
		.onTapGesture {
			model.setAsDefault()
		}
	}
}
