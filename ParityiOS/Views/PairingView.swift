@preconcurrency import AVFoundation
import ParityCompanionProtocol
import SwiftUI

/// Scans the pairing code Parity shows on the Mac (Settings › Squawk), or takes it pasted.
struct PairingView: View {
    @Environment(CompanionStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var invitation: PairingInvitation?
    @State private var error: String?
    @State private var cameraAllowed = AVCaptureDevice.authorizationStatus(for: .video) != .denied

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                if let invitation {
                    confirm(invitation)
                } else {
                    Text("Scan the pairing code.")
                        .font(.inter(23, .medium, relativeTo: .title2)).tracking(-0.6).foregroundStyle(Theme.text)
                    Text("In Parity on your Mac, open Settings › Squawk, choose Controller or Viewer, and show the code.")
                        .font(.inter(16)).foregroundStyle(Theme.textDim)

                    ZStack {
                        if cameraAllowed {
                            QRScannerView { code in handle(code) }
                        } else {
                            Text("Camera access is off. Turn it on for Parity in the Settings app, or paste the code below.")
                                .font(.inter(15)).foregroundStyle(Theme.textDim).padding()
                        }
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(Theme.text.opacity(0.7), lineWidth: 2)
                            .padding(36)
                            .allowsHitTesting(false)
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(1, contentMode: .fit)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.line))

                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.inter(14)).foregroundStyle(Theme.warning)
                    }

                    // PasteButton reads the clipboard only when tapped, so iOS doesn't ask permission.
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            if let text = strings.first { handle(text) } else { error = "There's no pairing link on the clipboard." }
                        }
                    }
                    .tint(Theme.text)
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)

                    Spacer()
                    Readout(parts: ["End-to-end encrypted", "No account"])
                }
            }
            .readableWidth(520)
            .padding(.horizontal, Theme.gutter)
            .padding(.top, 8)
            .screenBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task {
                if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                    cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
                }
            }
        }
        .presentationBackground(Theme.background)
    }

    private func confirm(_ invitation: PairingInvitation) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Pair with \(invitation.macName)?")
                .font(.inter(23, .medium, relativeTo: .title2)).tracking(-0.6).foregroundStyle(Theme.text)
            Text(invitation.role == .controller
                 ? "As a Controller, this \(Format.device) can see status, the wrap report and alerts, and start, pause or verify backups. Safety Holds are always reviewed on the Mac."
                 : "As a Viewer, this \(Format.device) can see status, the wrap report and alerts. It can't change backups.")
                .font(.inter(16)).foregroundStyle(Theme.textDim)
            Readout(parts: [invitation.role.displayName, "Code expires " + Format.time(invitation.expiresAt)])
            Spacer()
            Button {
                do {
                    try store.pair(with: invitation)
                    dismiss()
                } catch CompanionError.invitationExpired {
                    error = "That code has expired. Show a new one on the Mac."
                    self.invitation = nil
                } catch {
                    self.error = "Couldn't save the pairing: \(error.localizedDescription)"
                    self.invitation = nil
                }
            } label: {
                Text("Pair").frame(maxWidth: .infinity)
            }
            .buttonStyle(.primaryPill)
            Button {
                self.invitation = nil
            } label: {
                Text("Scan Again").frame(maxWidth: .infinity)
            }
            .buttonStyle(.pill)
        }
        .padding(.bottom, 12)
    }

    private func handle(_ code: String) {
        do {
            let scanned = try PairingInvitation(string: code)
            try scanned.validate()
            error = nil
            invitation = scanned
        } catch CompanionError.invitationExpired {
            error = "That code has expired. Show a new one on the Mac."
        } catch CompanionError.unsupportedVersion {
            error = "That code is from a newer Parity. Update this app."
        } catch {
            self.error = "That isn't a Parity pairing code."
        }
    }
}

/// A camera preview that reports the first QR code it sees.
struct QRScannerView: UIViewRepresentable {
    var onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let session = AVCaptureSession()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return view }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return view }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(context.coordinator, queue: .main)
        output.metadataObjectTypes = [.qr]
        context.coordinator.session = session
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) {
        let session = coordinator.session
        DispatchQueue.global(qos: .userInitiated).async { session?.stopRunning() }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        /// Keeps the camera image upright when an iPad is turned to landscape.
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let connection = previewLayer.connection else { return }
            let angle: CGFloat = switch window?.windowScene?.interfaceOrientation ?? .portrait {
            case .landscapeRight: 0
            case .landscapeLeft: 180
            case .portraitUpsideDown: 270
            default: 90
            }
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        let onCode: (String) -> Void
        var session: AVCaptureSession?
        private var lastCode: String?

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let code = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, code != lastCode else { return }
            lastCode = code
            MainActor.assumeIsolated { onCode(code) }
        }
    }
}

#if DEBUG
#Preview("Pairing") {
    PairingView()
        .environment(CompanionStore.preview(demo: false))
        .preferredColorScheme(.dark)
}
#endif
