import SwiftUI
import WebKit

/// "TEST" next to the provider while the Test AI Proxy server is selected.
struct AIProxyTestBadge: View {
    var body: some View {
        Text("TEST").font(.caption2.weight(.heavy)).foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Theme.warning, in: .capsule)
            .accessibilityLabel("Test server")
    }
}

/// Traces AI's mark: a sparkle on the accent, in a rounded tile.
/// (These three views are in Nurby's SettingsView too; keep the two in step.)
struct AIProxyMark: View {
    var size: CGFloat = 46

    var body: some View {
        Image(systemName: "sparkles")
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [Theme.accent, Color(hex: 0x1C7C8C)], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: .rect(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// One thing Traces AI gives you, in the signed-out card.
struct AIProxyPerk: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(.footnote).foregroundStyle(Theme.accent).frame(width: 20)
            Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Today's spend, with a bar against the daily limit when there is one (orange from 90%).
struct AIProxySpendMeter: View {
    let spent: Double
    let limit: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("Today")
                Spacer()
                Text(Usage.dollars(spent)).fontWeight(.semibold)
                if let limit { Text("of \(Usage.dollars(limit))").foregroundStyle(.secondary) }
            }
            .monospacedDigit()
            if let limit, limit > 0 {
                ProgressView(value: min(max(spent, 0), limit), total: limit)
                    .tint(spent >= limit * 0.9 ? Color.orange : Theme.accent)
                    .accessibilityLabel("Today's spend against the daily limit")
            }
        }
        .padding(.vertical, 2)
    }
}

/// The AI Proxy account dashboard (card, receipts, daily limit, usage), signed in with the stored key.
/// Stripe pages open in the same view. Nothing is kept between presentations; closing refreshes the
/// status (a 401 there means this app was disconnected: signed out).
struct ManageAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if let req = AIProxy.shared.manageRequest() {
                    ManageWebView(request: req, loading: $loading)
                } else {
                    ContentUnavailableView("Not signed in", systemImage: "person.crop.circle.badge.exclamationmark",
                                           description: Text("Sign in to Traces AI in Settings first."))
                }
            }
            .overlay { if loading, AIProxy.shared.signedIn { ProgressView() } }
            .navigationTitle("Traces AI account")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if AIProxy.shared.isTest { ToolbarItem(placement: .principal) { HStack { Text("Traces AI account").font(.headline); AIProxyTestBadge() } } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 640)
        #endif
        .onDisappear { Task { await AIProxy.shared.refreshStatus() } }
    }
}

#if os(macOS)
private typealias ViewRepresentable = NSViewRepresentable
#else
private typealias ViewRepresentable = UIViewRepresentable
#endif

private struct ManageWebView: ViewRepresentable {
    let request: URLRequest
    @Binding var loading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(loading: $loading) }

    private func make(_ c: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = c
        web.uiDelegate = c
        web.load(request)
        return web
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    #else
    func makeUIView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    #endif

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loading: Binding<Bool>
        init(loading: Binding<Bool>) { self.loading = loading }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading.wrappedValue = false }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loading.wrappedValue = false }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loading.wrappedValue = false }

        /// Links that want a new window (Stripe, receipts) open in this one.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
    }
}
