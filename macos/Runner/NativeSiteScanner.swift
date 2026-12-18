import Foundation
import WebKit
import Network

/// A bounded, cookie-free WebKit visit. Never reads the user's browser session.
@MainActor final class NativeSiteScanner: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private var webView: WKWebView?
    private var completion: ((Result<[String: Any], Error>) -> Void)?
    private var deadline, quiet: Timer?
    private var hosts = Set<String>()
    private var loaded = false
    private var finalURL = ""
    private var settleAfter = Date.distantPast
    private let world = WKContentWorld.world(name: "CustomVPN dependencies")

    func scan(url: URL, proxyPort: UInt16, password: String? = nil, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard self.completion == nil else { completion(.failure(ScanError("Сканер уже занят"))); return }
        guard #available(macOS 14.0, *) else { completion(.failure(ScanError("Автосбор зависимостей требует macOS 14 или новее"))); return }
        guard ["http", "https"].contains(url.scheme ?? ""), url.host != nil, proxyPort > 0 else {
            completion(.failure(ScanError("Некорректные параметры сканирования"))); return
        }
        self.completion = completion
        hosts = []; loaded = false; finalURL = ""
        let data = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort)!))
        proxy.allowFailover = false
        if let password { proxy.applyCredential(username: "customvpn-scan", password: password) }
        data.proxyConfigurations = [proxy]
        let config = WKWebViewConfiguration()
        config.websiteDataStore = data
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.add(self, contentWorld: world, name: "cvpnDependencies")
        config.userContentController.addUserScript(WKUserScript(source: """
        (() => {
          const post = urls => window.webkit.messageHandlers.cvpnDependencies.postMessage(urls);
          const send = entries => window.webkit.messageHandlers.cvpnDependencies.postMessage(
            entries.filter(e => !['beacon', 'ping'].includes(e.initiatorType)).slice(0, 512).map(e => e.name));
          // Failed cross-origin requests and lazy images can be absent from timing.
          const resources = () => {
            const urls = [];
            for (const el of Array.from(document.querySelectorAll('img,script,link[rel="stylesheet"],iframe,source,video,audio,object')).slice(0, 256)) {
              for (const value of [el.currentSrc, el.src, el.poster, el.data, el.href]) {
                if (typeof value === 'string' && value) urls.push(value);
              }
              if (el.srcset) {
                for (const item of el.srcset.split(',')) {
                  try { urls.push(new URL(item.trim().split(/\\s+/)[0], document.baseURI).href); } catch (_) {}
                }
              }
            }
            post(urls.slice(0, 512));
          };
          let pending;
          new MutationObserver(() => {
            clearTimeout(pending); pending = setTimeout(resources, 100);
          }).observe(document, {subtree: true, childList: true, attributes: true, attributeFilter: ['src', 'srcset', 'poster', 'data', 'href']});
          performance.setResourceTimingBufferSize(512);
          new PerformanceObserver(list => send(list.getEntries())).observe({type: 'resource', buffered: true});
          window.addEventListener('load', () => { send(performance.getEntriesByType('resource')); resources(); });
          post([location.href]);
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        webView = view; view.navigationDelegate = self
        deadline = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
          Task { @MainActor in
            guard let self else { return }
            if self.loaded { self.finish(.success(["hosts": self.hosts.sorted(), "partial": true, "url": self.finalURL])) }
            else { self.finish(.failure(ScanError("Сайт не загрузился за 15 секунд. Старые зависимости сохранены."))) }
          }
        }
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let values = message.body as? [String], completion != nil else { return }
        let previousCount = hosts.count
        for value in values.prefix(512) {
            guard let url = URL(string: value), ["http", "https"].contains(url.scheme ?? ""),
                  let host = url.host?.lowercased(), host.count <= 253 else { continue }
            if Self.allowedHost(host) { hosts.insert(host) }
        }
        if hosts.count > 128 { finish(.failure(ScanError("Сайт запросил слишком много доменов"))); return }
        if loaded && hosts.count != previousCount { waitForQuiet() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        finalURL = webView.url?.absoluteString ?? ""
        settleAfter = Date().addingTimeInterval(6)
        waitForQuiet()
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loaded = false; quiet?.invalidate(); quiet = nil
    }
    private func waitForQuiet() {
        quiet?.invalidate()
        quiet = Timer.scheduledTimer(withTimeInterval: max(3, settleAfter.timeIntervalSinceNow), repeats: false) { [weak self] _ in
          Task { @MainActor in
            guard let self else { return }
            self.finish(.success(["hosts": self.hosts.sorted(), "partial": false, "url": self.finalURL]))
          }
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse,
           !(200...399).contains(response.statusCode) {
            decisionHandler(.cancel)
            finish(.failure(ScanError("Сайт вернул HTTP \(response.statusCode). Старые зависимости сохранены.")))
        } else { decisionHandler(.allow) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if (error as NSError).code != NSURLErrorCancelled { finish(.failure(error)) } }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if (error as NSError).code != NSURLErrorCancelled { finish(.failure(error)) } }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, ["http", "https"].contains(url.scheme ?? ""),
              let host = url.host, Self.allowedHost(host) else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }
    static func allowedHost(_ value: String) -> Bool {
        let host = value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || !host.contains(".") && !host.contains(":") ||
            [".local", ".localhost", ".lan", ".internal", ".home", ".home.arpa"].contains(where: { host.hasSuffix($0) }) { return false }
        if let ip = IPv4Address(host) {
            let b = Array(ip.rawValue)
            return b[0] != 0 && b[0] != 10 && b[0] != 127 && b[0] < 224 &&
              !(b[0] == 169 && b[1] == 254) && !(b[0] == 172 && (16...31).contains(b[1])) &&
              !(b[0] == 192 && b[1] == 168) && !(b[0] == 100 && (64...127).contains(b[1]))
        }
        if let ip = IPv6Address(host) {
            let b = Array(ip.rawValue)
            return b[0] != 0 && b[0] & 0xfe != 0xfc && !(b[0] == 0xfe && b[1] & 0xc0 == 0x80) && b[0] != 0xff
        }
        return true
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(ScanError("Сканирование прервано WebKit"))) }
    private func finish(_ result: Result<[String: Any], Error>) {
        guard let callback = completion else { return }
        completion = nil
        deadline?.invalidate(); quiet?.invalidate(); deadline = nil; quiet = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "cvpnDependencies", contentWorld: world)
        webView?.configuration.userContentController.removeAllUserScripts()
        webView?.navigationDelegate = nil; webView = nil
        callback(result)
    }
    private struct ScanError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
