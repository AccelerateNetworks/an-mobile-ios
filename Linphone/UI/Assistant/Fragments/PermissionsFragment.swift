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

struct PermissionsFragment: View {
	
	var permissionManager = PermissionManager.shared
	
	@Environment(\.dismiss) var dismiss
	
	// #23: the contacts row offers "No" / "Import contacts" unless provisioning turned import off.
	@State private var showContactsChoice = AppServices.corePreferences.showImportNativeContactsChoice
	// nil until the user picks; then whether they chose to import.
	@State private var contactsChoice: Bool? = AppServices.corePreferences.importNativeContactsChosenByUser
		? AppServices.corePreferences.importNativeContacts : nil
	
	var body: some View {
		GeometryReader { geometry in
			if #available(iOS 16.4, *) {
				ScrollView(.vertical) {
					innerScrollView(geometry: geometry)
				}
				.scrollBounceBehavior(.basedOnSize)
			} else {
				ScrollView(.vertical) {
					innerScrollView(geometry: geometry)
				}
			}
		}
		.navigationViewStyle(StackNavigationViewStyle())
		.navigationBarHidden(true)
		.edgesIgnoringSafeArea(.bottom)
		.edgesIgnoringSafeArea(.horizontal)
		.onReceive(permissionManager.$allPermissionsHaveBeenDisplayed, perform: { (granted) in
			if granted {
				withAnimation {
					SharedMainViewModel.shared.changeWelcomeView()
				}
			}
		})
	}
	
	func innerScrollView(geometry: GeometryProxy) -> some View {
		VStack {
			ZStack {
				HStack {
					Image("caret-left")
						.renderingMode(.template)
						.resizable()
						.foregroundStyle(Color.grayMain2c500)
						.frame(width: 25, height: 25)
						.padding(.all, 10)
						.onTapGesture {
							withAnimation {
								dismiss()
							}
						}
					Spacer()
				}
				
				Text("assistant_permissions_title")
					.default_text_style_800(styleSize: 20)
			}
			.frame(width: geometry.size.width)
			.padding(.top, 10)
			.padding(.bottom, 20)
			
			Text(String(format: String(localized: "assistant_permissions_subtitle"), Bundle.main.displayName))
				.default_text_style(styleSize: 15)
				.multilineTextAlignment(.center)
			
			Spacer()
			
			VStack(alignment: .leading) {
				HStack {
					HStack(alignment: .center) {
						Image("bell-ringing")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.grayMain2c500)
							.frame(width: 20, height: 20, alignment: .leading)
					}
					.padding(16)
					.background(Color.grayMain2c200)
					.cornerRadius(40)
					
					Text("assistant_permissions_post_notifications_title")
						.default_text_style(styleSize: 15)
						.padding(.leading, 10)
				}
				.padding(.bottom)
				
				if showContactsChoice {
					HStack {
						HStack(alignment: .center) {
							Image("address-book")
								.renderingMode(.template)
								.resizable()
								.foregroundStyle(Color.grayMain2c500)
								.frame(width: 20, height: 20, alignment: .leading)
						}
						.padding(16)
						.background(Color.grayMain2c200)
						.cornerRadius(40)
						
						VStack(alignment: .leading, spacing: 8) {
							Text(.init(String(format: String(localized: "assistant_permissions_read_contacts_title"), Bundle.main.displayName)))
								.default_text_style(styleSize: 15)
							
							if let importContacts = contactsChoice {
								HStack(spacing: 6) {
									Image(importContacts ? "check" : "x")
										.renderingMode(.template)
										.resizable()
										.foregroundStyle(Color.grayMain2c500)
										.frame(width: 16, height: 16)
									
									if importContacts {
										Text("assistant_permissions_contacts_import_chosen")
											.default_text_style(styleSize: 14)
									} else {
										Text("assistant_permissions_contacts_import_skipped")
											.default_text_style(styleSize: 14)
									}
								}
								.accessibilityIdentifier("permissions_contacts_choice_status")
							} else {
								HStack(spacing: 10) {
									Button {
										permissionManager.chooseNotToImportContacts()
										withAnimation {
											contactsChoice = false
										}
									} label: {
										Text("assistant_permissions_contacts_import_no")
											.default_text_style_orange_600(styleSize: 15)
											.frame(height: 20)
									}
									.padding(.horizontal, 16)
									.padding(.vertical, 6)
									.cornerRadius(60)
									.overlay(
										RoundedRectangle(cornerRadius: 60)
											.inset(by: 0.5)
											.stroke(Color.orangeMain500, lineWidth: 1)
									)
									.accessibilityIdentifier("permissions_contacts_no_button")
									
									Button {
										permissionManager.chooseToImportContacts()
										withAnimation {
											contactsChoice = true
										}
									} label: {
										Text("assistant_permissions_contacts_import_yes")
											.default_text_style_white_600(styleSize: 15)
											.frame(height: 20)
									}
									.padding(.horizontal, 16)
									.padding(.vertical, 6)
									.background(Color.orangeMain500)
									.cornerRadius(60)
									.accessibilityIdentifier("permissions_contacts_import_button")
								}
							}
						}
						.padding(.leading, 10)
					}
					.padding(.bottom)
				}
				
				HStack {
					HStack(alignment: .center) {
						Image("microphone")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.grayMain2c500)
							.frame(width: 20, height: 20, alignment: .leading)
					}
					.padding(16)
					.background(Color.grayMain2c200)
					.cornerRadius(40)
					
					Text("assistant_permissions_record_audio_title")
						.default_text_style(styleSize: 15)
						.padding(.leading, 10)
				}
				.padding(.bottom)
				
				HStack {
					HStack(alignment: .center) {
						Image("video-camera")
							.renderingMode(.template)
							.resizable()
							.foregroundStyle(Color.grayMain2c500)
							.frame(width: 20, height: 20, alignment: .leading)
					}
					.padding(16)
					.background(Color.grayMain2c200)
					.cornerRadius(40)
					
					Text("assistant_permissions_access_camera_title")
						.default_text_style(styleSize: 15)
						.padding(.leading, 10)
				}
				.padding(.bottom)
			}
			.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
			.frame(maxHeight: .infinity)
			.padding(.horizontal, 20)
			
			Spacer()
			
			Button(action: {
				withAnimation {
					SharedMainViewModel.shared.changeWelcomeView()
				}
			}, label: {
				Text("assistant_permissions_skip_permissions")
					.default_text_style_orange_600(styleSize: 20)
					.frame(height: 35)
					.frame(maxWidth: .infinity)
			})
			.padding(.horizontal, 20)
			.padding(.vertical, 10)
			.cornerRadius(60)
			.overlay(
				RoundedRectangle(cornerRadius: 60)
					.inset(by: 0.5)
					.stroke(Color.orangeMain500, lineWidth: 1)
			)
			.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
			.padding(.horizontal)
			.accessibilityIdentifier("permissions_skip_button")
			
			Button {
				permissionManager.getPermissions()
			} label: {
				Text("assistant_permissions_grant_all_of_them")
					.default_text_style_white_600(styleSize: 20)
					.frame(height: 35)
					.frame(maxWidth: .infinity)
			}
			.padding(.horizontal, 20)
			.padding(.vertical, 10)
			.background(Color.orangeMain500)
			.cornerRadius(60)
			.frame(maxWidth: SharedMainViewModel.shared.maxWidth)
			.padding(.horizontal)
			.padding(.bottom)
			
			Image("mountain2")
				.resizable()
				.scaledToFill()
				.frame(width: geometry.size.width, height: 60)
				.clipped()
		}
		.frame(minHeight: geometry.size.height)
	}
}

#Preview {
	PermissionsFragment()
}
