import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ParityCompanionProtocol
import SwiftUI

struct SquawkSettingsView: View {
    private static let downloadURL = URL(string: "https://paritycapture.com/squawk")!

    @Environment(AppModel.self) private var model
    var onLayoutChange: (() -> Void)? = nil

    @State private var selectedRole: CompanionRole = .controller
    @State private var copiedLink = false
    @State private var showingDownloadQR = false
    @State private var copiedDownloadLink = false

    var body: some View {
        let server = model.companion
        Form {
            Section {
                Toggle("Allow Parity Squawk on iPhone and iPad", isOn: Binding(
                    get: { model.settings.squawkEnabled },
                    set: { enabled in
                        model.setSquawkEnabled(enabled)
                        onLayoutChange?()
                    }
                ))
                LabeledContent("Status") {
                    statusBadge(server: server)
                }
                if model.settings.squawkEnabled, !server.pairedDevices.isEmpty {
                    LabeledContent("Relay") {
                        let up = server.relayConnectedDeviceIDs.count
                        Text(up == server.pairedDevices.count ? "Connected" : up > 0 ? "\(up) of \(server.pairedDevices.count) connected" : "Connecting…")
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("iPhone & iPad app") {
                    Button {
                        showingDownloadQR = true
                    } label: {
                        Label("Get Parity Squawk…", systemImage: "qrcode")
                    }
                    .popover(isPresented: $showingDownloadQR, arrowEdge: .trailing) {
                        downloadQRPopover
                    }
                }
            } header: {
                Text("Parity Squawk")
            } footer: {
                Text("Monitor sessions, cards, backups and wrap reports from Parity Squawk on iPhone or iPad. On the same Wi-Fi it connects directly; anywhere else it goes through the relay. Everything is end-to-end encrypted, so the relay can't read it.")
            }

            if model.settings.squawkEnabled {
                Section {
                    if let invitation = server.activeInvitation {
                        pairingCard(for: invitation)
                    } else {
                        Picker("Role for new device", selection: $selectedRole) {
                            Text("Controller").tag(CompanionRole.controller)
                            Text("Viewer").tag(CompanionRole.viewer)
                        }
                        Button("Show Pairing Code") {
                            server.beginPairing(role: selectedRole)
                            onLayoutChange?()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if let notice = server.lastPairedNotice {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(notice)
                                .font(.callout)
                        }
                    }
                } header: {
                    Text("Pair a Device")
                } footer: {
                    Text("Controllers can start, pause, and verify backups remotely. Viewers are read-only for photographers or producers. Safety Holds can never be approved from a phone.")
                }
            }

            Section {
                if server.pairedDevices.isEmpty {
                    Text("No devices paired yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(server.pairedDevices) { device in
                        pairedDeviceRow(device, server: server)
                    }
                }
            } header: {
                Text("Paired Devices")
            } footer: {
                if !server.pairedDevices.isEmpty {
                    Text("Removing a device immediately disconnects it and deletes its encryption keys from this Mac’s Keychain. To change a device’s role, remove it and pair it again.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: server.activeInvitation?.secret) { _, _ in onLayoutChange?() }
        .onChange(of: server.pairedDevices.count) { _, _ in onLayoutChange?() }
        .onChange(of: server.lastPairedNotice) { _, _ in onLayoutChange?() }
    }

    @ViewBuilder
    private func statusBadge(server: CompanionServer) -> some View {
        if !model.settings.squawkEnabled {
            Text("Off")
                .foregroundStyle(.secondary)
        } else if let error = server.listenerError {
            HStack(spacing: 5) {
                Circle().fill(.orange).frame(width: 7, height: 7)
                Text(error)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else if server.advertisingStalled {
            HStack(spacing: 5) {
                Circle().fill(.orange).frame(width: 7, height: 7)
                Text("Not visible on the network. Check Local Network for Parity in System Settings › Privacy & Security.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if server.isListening && server.isAdvertising {
            HStack(spacing: 5) {
                Circle().fill(.green).frame(width: 7, height: 7)
                let count = server.connectedDeviceIDs.count
                Text(count > 0 ? "Listening · \(Fmt.plural(count, "device")) connected" : "Listening on local network")
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Starting…")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var downloadQRPopover: some View {
        VStack(spacing: 10) {
            Text("Get Parity Squawk")
                .font(.headline)

            if let qrImage = QRCodeRenderer.image(for: Self.downloadURL.absoluteString) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 176, height: 176)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.separator.opacity(0.4), lineWidth: 0.5)
                    )
            }

            Text("Scan with your iPhone or iPad camera to download Parity Squawk.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text(Self.downloadURL.absoluteString.replacingOccurrences(of: "https://", with: ""))
                .font(.caption.monospaced())
                .foregroundStyle(.tertiary)

            HStack(spacing: 8) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.downloadURL.absoluteString, forType: .string)
                    copiedDownloadLink = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedDownloadLink = false
                    }
                } label: {
                    Label(copiedDownloadLink ? "Copied" : "Copy Link", systemImage: copiedDownloadLink ? "checkmark" : "doc.on.doc")
                }

                Button("Open Link") {
                    NSWorkspace.shared.open(Self.downloadURL)
                }
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 248)
    }

    @ViewBuilder
    private func pairingCard(for invitation: PairingInvitation) -> some View {
        VStack(spacing: 10) {
            if let qrImage = QRCodeRenderer.image(for: invitation.url.absoluteString) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 176, height: 176)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.separator.opacity(0.4), lineWidth: 0.5)
                    )
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(0, Int(invitation.expiresAt.timeIntervalSince(context.date).rounded(.down)))
                let mins = remaining / 60
                let secs = remaining % 60
                Text(remaining > 0
                     ? "Scan with Parity Squawk · \(invitation.role.displayName) · expires in \(mins):\(String(format: "%02d", secs))"
                     : "Pairing code expired")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HStack(spacing: 8) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
                    copiedLink = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedLink = false
                    }
                } label: {
                    Label(copiedLink ? "Copied" : "Copy Link", systemImage: copiedLink ? "checkmark" : "doc.on.doc")
                }

                Button("New Code") {
                    model.companion.beginPairing(role: invitation.role)
                }

                Button("Cancel") {
                    model.companion.cancelPairing()
                    onLayoutChange?()
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func pairedDeviceRow(_ device: PairedCompanionDevice, server: CompanionServer) -> some View {
        let isConnected = server.connectedDeviceIDs.contains(device.id)
        HStack(spacing: 8) {
            Image(systemName: "iphone")
                .foregroundStyle(isConnected ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                if isConnected {
                    Text("Connected on local network")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if let seen = device.lastSeenAt {
                    Text("Last seen \(Fmt.relative(seen))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Paired \(Fmt.relative(device.pairedAt))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Text(device.role.displayName)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button {
                server.revokeDevice(device.id)
                onLayoutChange?()
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove Device")
        }
    }
}

/// Renders crisp monochrome QR codes using CoreImage without anti-aliased blur.
private enum QRCodeRenderer {
    private static let context = CIContext()

    static func image(for string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

#if DEBUG
#Preview("Squawk") {
    SquawkSettingsView()
        .environment(AppModel.preview())
}
#endif
