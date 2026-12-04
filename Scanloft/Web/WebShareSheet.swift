import SwiftUI

/// Controls for the web viewer: an on/off switch, the link to open and a QR code for it.
struct WebShareSheet: View {
    @EnvironmentObject private var store: CaptureStore
    @EnvironmentObject private var webShare: WebShareController
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Toggle(isOn: Binding(get: { webShare.isOn }, set: { $0 ? webShare.start(store: store) : webShare.stop() })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Share on this network").font(.headline)
                            Text("View your captures in a browser on another device.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(Theme.accent)
                    .padding(14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))

                    content

                    Label("While this is on, anyone on the same network who has the link can view and download every capture. The link changes each time you turn sharing on.",
                          systemImage: "lock.shield")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Label("Keep Scanloft open on screen: sharing stops when the app goes to the background or the device locks.",
                          systemImage: "iphone")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .background(Theme.background)
            .navigationTitle("Web Viewer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { webShare.refreshAddress() }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch webShare.status {
        case .off:
            EmptyView()
        case .starting:
            HStack(spacing: 10) {
                ProgressView()
                Text("Starting…").foregroundStyle(.secondary)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.orange)
        case .on(let address, _):
            if address == nil {
                VStack(alignment: .leading, spacing: 10) {
                    Label("No Wi-Fi connection", systemImage: "wifi.slash").font(.headline)
                    Text("Connect this device to the same Wi-Fi network as the device you want to view on.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Check again") { webShare.refreshAddress() }
                        .buttonStyle(.bordered)
                }
            } else if let url = webShare.url {
                linkCard(url)
            }
        }
    }

    private func linkCard(_ url: String) -> some View {
        VStack(spacing: 16) {
            if let qr = WebShareController.qrCode(for: url) {
                Image(uiImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 190, height: 190)
                    .padding(12)
                    .background(.white, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityLabel("QR code for the web viewer link")
            }
            Text("Scan the code, or open this link in a browser on the same Wi-Fi:")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(url)
                .font(.callout.monospaced().weight(.semibold))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.string = url
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                StatPill(symbol: "key", text: "Code \(webShare.accessCode)")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16))
    }
}
