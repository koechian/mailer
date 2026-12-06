import SwiftUI
import WebKit

/// Live rendered preview of the outgoing email HTML (`ComposeMarkdown.html`),
/// updated in place via DOM swap so Split mode never flickers or jumps scroll
/// while you type.
struct ComposePreviewView: NSViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        context.coordinator.pendingHTML = html
        view.loadHTMLString(Self.shellHTML, baseURL: nil)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(html, in: view)
    }

    private static let shellHTML = """
    <!doctype html><html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline';">
    <meta name="referrer" content="no-referrer">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
      html, body { margin: 0; padding: 0; background: #fff; }
      body { padding: 14px 20px 24px 20px; font: 14px/1.6 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif;
             color: #18181b; overflow-wrap: break-word; -webkit-text-size-adjust: 100%; }
      a { color: #2563eb; }
      pre { white-space: pre-wrap; }
      table { max-width: 100%; }
    </style></head><body><div id="content"></div></body></html>
    """

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded = false
        var pendingHTML = ""
        private var lastRendered: String?

        func update(_ html: String, in webView: WKWebView) {
            pendingHTML = html
            guard loaded, lastRendered != html else { return }
            apply(html, in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            apply(pendingHTML, in: webView)
        }

        private func apply(_ html: String, in webView: WKWebView) {
            lastRendered = html
            guard let data = try? JSONEncoder().encode(html),
                  let literal = String(data: data, encoding: .utf8) else { return }
            let js = "var el = document.getElementById('content'); if (el) { el.innerHTML = \(literal); }"
            webView.evaluateJavaScript(js, in: nil, in: .defaultClient) { _ in }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            if action.navigationType == .linkActivated {
                if let url, HTMLView.opensExternally(url) { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
            } else if action.targetFrame?.isMainFrame == true, url?.scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}
