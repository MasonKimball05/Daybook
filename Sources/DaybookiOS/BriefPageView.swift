import SwiftUI
import UIKit
import WebKit

/// The brief's drawn page, as the Mac shows it: the headline, the drawing and the
/// sections, laid out for the phone's width by the page itself. It scrolls and
/// zooms, and links open in Safari (or in Daybook, for daybook:// ones).
struct BriefPageView: UIViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // The page is self-contained; it has no reason to reach the network.
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.loadHTMLString(html, baseURL: nil)
        context.coordinator.loaded = html
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.loaded != html else { return }
        context.coordinator.loaded = html
        view.loadHTMLString(html, baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded = ""

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            await UIApplication.shared.open(url)
            return .cancel
        }
    }
}

/// A brief: its drawn page when the Mac sent one, with the text version a tap
/// away; just the text otherwise.
struct BriefContent: View {
    let brief: CalendarStore.PostedBrief
    @State private var asText = false

    var body: some View {
        Group {
            if let html = brief.html, !asText {
                BriefPageView(html: html).ignoresSafeArea(edges: .bottom)
            } else {
                BriefTextView(markdown: brief.markdown)
            }
        }
        .toolbar {
            if brief.html != nil {
                ToolbarItem(placement: .topBarLeading) {
                    Button { asText.toggle() } label: {
                        Label(asText ? "Page" : "Text", systemImage: asText ? "doc.richtext" : "text.alignleft")
                    }
                }
            }
        }
    }
}
