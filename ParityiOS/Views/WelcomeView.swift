import SwiftUI

/// First launch: the site's hero, with pairing and the demo as the two calls to action.
struct WelcomeView: View {
    @Environment(CompanionStore.self) private var store
    @State private var showPairing = false
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Wordmark(subtitle: "Squawk")
                .padding(.top, 12)

            Spacer(minLength: 32)

            VStack(alignment: .leading, spacing: 18) {
                Text("Every frame accounted for.")
                    .foregroundStyle(Theme.text)
                + Text("\nFrom your pocket.")
                    .foregroundStyle(Theme.textDim)
            }
            .font(.inter(40, .medium, relativeTo: .largeTitle))
            .tracking(-1.2)
            .lineSpacing(-2)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 10)

            Text("Wrap reports, backup status and alerts from Parity on your Mac. Start or pause a backup from the cart, the set or the car park.")
                .font(.inter(17))
                .foregroundStyle(Theme.textDim)
                .padding(.top, 18)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 10)

            Readout(parts: ["No account", "End-to-end encrypted", "Free"])
                .padding(.top, 20)

            Spacer(minLength: 32)

            VStack(alignment: .leading, spacing: 12) {
                Button {
                    showPairing = true
                } label: {
                    Label("Pair with a Mac", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.primaryPill)

                Button {
                    store.addDemo()
                } label: {
                    Text("Try the demo").frame(maxWidth: .infinity)
                }
                .buttonStyle(.pill)

                Text("In Parity on your Mac, open Settings › Squawk and show the pairing code.")
                    .font(.inter(13))
                    .foregroundStyle(Theme.textFaint)
                    .padding(.top, 6)
            }
            .padding(.bottom, 12)
        }
        .readableWidth(560)
        .padding(.horizontal, Theme.gutter)
        .screenBackground()
        .sheet(isPresented: $showPairing) { PairingView() }
        .onAppear {
            withAnimation(.easeOut(duration: 0.8)) { appeared = true }
        }
    }
}

#if DEBUG
#Preview("Welcome") {
    WelcomeView()
        .environment(CompanionStore.preview(demo: false))
        .preferredColorScheme(.dark)
}
#endif
