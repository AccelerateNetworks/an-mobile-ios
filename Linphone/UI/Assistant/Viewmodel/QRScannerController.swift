/*
 * Copyright (c) 2010-2023 Belledonne Communications SARL.
 *
 * This file is part of Linphone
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

import Foundation
import SwiftUI
import AVFoundation

enum QRScannerCameraAction: Equatable {
	case startSession
	case requestPermission
	case showDenied
}

enum QRScannerCameraState: Equatable {
	case ready
	case denied
	case unavailable
}

class QRScannerController: UIViewController {
	var captureSession = AVCaptureSession()
	var videoPreviewLayer: AVCaptureVideoPreviewLayer?
	var qrCodeFrameView: UIView?

	var delegate: AVCaptureMetadataOutputObjectsDelegate?
	var onCameraStateChanged: ((QRScannerCameraState) -> Void)?

	private let sessionQueue = DispatchQueue(label: "com.acceleratenetworks.qrscanner.session", qos: .userInitiated)
	private var isSessionConfigured = false

	static func cameraAction(for status: AVAuthorizationStatus) -> QRScannerCameraAction {
		switch status {
		case .authorized:
			return .startSession
		case .notDetermined:
			return .requestPermission
		case .denied, .restricted:
			return .showDenied
		@unknown default:
			return .showDenied
		}
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		view.backgroundColor = .black
	}

	override func viewWillAppear(_ animated: Bool) {
		super.viewWillAppear(animated)
		requestCameraAccessAndStartIfAuthorized()
	}

	override func viewDidLayoutSubviews() {
		super.viewDidLayoutSubviews()
		videoPreviewLayer?.frame = view.layer.bounds
	}

	override func viewWillDisappear(_ animated: Bool) {
		super.viewWillDisappear(animated)
		let session = captureSession
		sessionQueue.async {
			if session.isRunning {
				session.stopRunning()
			}
		}
	}

	private func notifyCameraState(_ state: QRScannerCameraState) {
		DispatchQueue.main.async { [weak self] in
			self?.onCameraStateChanged?(state)
		}
	}

	private func requestCameraAccessAndStartIfAuthorized() {
		switch Self.cameraAction(for: AVCaptureDevice.authorizationStatus(for: .video)) {
		case .startSession:
			configureAndStartCaptureSession()
		case .requestPermission:
			AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
				DispatchQueue.main.async {
					PermissionManager.shared.cameraPermissionGranted = granted
					guard let self = self else { return }
					guard granted else {
						Log.warn("[QRScanner] Camera permission denied by user")
						self.onCameraStateChanged?(.denied)
						return
					}
					guard self.isViewLoaded, self.view.window != nil else { return }
					self.configureAndStartCaptureSession()
				}
			}
		case .showDenied:
			Log.warn("[QRScanner] Camera permission unavailable (denied or restricted)")
			notifyCameraState(.denied)
		}
	}

	private func configureAndStartCaptureSession() {
		let delegateRef = delegate
		let session = captureSession
		sessionQueue.async { [weak self] in
			guard let self = self else { return }

			if !self.isSessionConfigured {
				guard let captureDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
					Log.error("[QRScanner] Failed to get the back camera device")
					self.notifyCameraState(.unavailable)
					return
				}

				let videoInput: AVCaptureDeviceInput
				do {
					videoInput = try AVCaptureDeviceInput(device: captureDevice)
				} catch {
					Log.error("[QRScanner] Failed to create camera input: \(error.localizedDescription)")
					self.notifyCameraState(.unavailable)
					return
				}

				session.beginConfiguration()
				guard session.canAddInput(videoInput) else {
					session.commitConfiguration()
					Log.error("[QRScanner] Cannot add camera input to capture session")
					self.notifyCameraState(.unavailable)
					return
				}
				session.addInput(videoInput)

				let captureMetadataOutput = AVCaptureMetadataOutput()
				guard session.canAddOutput(captureMetadataOutput) else {
					session.commitConfiguration()
					Log.error("[QRScanner] Cannot add metadata output to capture session")
					self.notifyCameraState(.unavailable)
					return
				}
				session.addOutput(captureMetadataOutput)
				captureMetadataOutput.setMetadataObjectsDelegate(delegateRef, queue: DispatchQueue.main)
				if captureMetadataOutput.availableMetadataObjectTypes.contains(.qr) {
					captureMetadataOutput.metadataObjectTypes = [.qr]
				}
				session.commitConfiguration()
				self.isSessionConfigured = true

				DispatchQueue.main.async { [weak self] in
					guard let self = self, self.videoPreviewLayer == nil else { return }
					let previewLayer = AVCaptureVideoPreviewLayer(session: session)
					previewLayer.videoGravity = AVLayerVideoGravity.resizeAspectFill
					previewLayer.frame = self.view.layer.bounds
					self.view.layer.addSublayer(previewLayer)
					self.videoPreviewLayer = previewLayer
				}
			}

			if !session.isRunning {
				session.startRunning()
			}
			self.notifyCameraState(.ready)
		}
	}
}
