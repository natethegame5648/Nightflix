import SwiftUI
import WebKit
import OSLog

/// SwiftUI wrapper around WKWebView so the provider's player stays integrated in the app.
struct WebView: UIViewRepresentable {
    let url: URL
    /// Bump to force a fresh load of `url` (e.g. a "Try Again" button).
    var reloadToken: Int = 0
    @Binding var isLoading: Bool
    @Binding var errorMessage: String?
    let airPlaySession: AirPlayPlaybackSession
    /// Called on the main thread for every message the player page sends.
    var onMessage: ((PlayerBridgeMessage) -> Void)? = nil

    /// Name of the JS message channel used by the injected bridge script.
    private static let messageHandlerName = "nightflixPlayerEvents"

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isLoading: $isLoading,
            errorMessage: $errorMessage,
            onMessage: onMessage,
            airPlaySession: airPlaySession
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false

        let contentController = configuration.userContentController
        contentController.add(
            WeakScriptMessageHandler(context.coordinator),
            name: Self.messageHandlerName
        )
        contentController.addUserScript(
            WKUserScript(
                source: Self.playerBridgeScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        contentController.addUserScript(
            WKUserScript(
                source: Self.resumeLoopGuardScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.allowsBackForwardNavigationGestures = false
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        airPlaySession.attach(webView)
        context.coordinator.load(url, reloadToken: reloadToken, in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onMessage = onMessage
        airPlaySession.attach(webView)
        context.coordinator.load(url, reloadToken: reloadToken, in: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // Stop audio immediately when the player closes instead of waiting for
        // the web view to be deallocated.
        coordinator.cancelLoadTimeout()
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: messageHandlerName)
        coordinator.airPlaySession.detach(webView)
    }

    /// Forwards the player's `postMessage` traffic to native code. VidFast posts
    /// `PLAYER_EVENT` envelopes and a `status` object; Videasy-style providers post
    /// flat progress payloads (sometimes as JSON strings). Anything else sharing the
    /// window is ignored. Touches on the page are reported (throttled) so the app can
    /// show its own chrome together with the player's controls.
    private static let playerBridgeScript = """
    (function () {
        var handlers = window.webkit && window.webkit.messageHandlers;
        var channel = handlers && handlers.\(messageHandlerName);
        if (!channel) { return; }

        function post(payload) {
            try { channel.postMessage(payload); } catch (e) {}
        }

        function normalize(raw) {
            var payload = raw;
            if (typeof raw === "string") {
                try { payload = JSON.parse(raw); } catch (e) { return null; }
            }
            if (!payload || typeof payload !== "object") { return null; }
            return payload;
        }

        function shouldForward(payload) {
            if (payload.type === "PLAYER_EVENT") {
                return !!payload.data && typeof payload.data === "object";
            }
            if (payload.event === "status") { return true; }
            var hasPosition = payload.timestamp !== undefined || payload.progress !== undefined;
            var hasIdentity = payload.id !== undefined || payload.type !== undefined;
            return hasPosition && hasIdentity;
        }

        window.addEventListener("message", function (event) {
            var payload = normalize(event.data);
            if (!payload || !shouldForward(payload)) { return; }
            try { post(JSON.parse(JSON.stringify(payload))); } catch (e) {}
        }, false);

        var lastTouch = 0;
        function reportInteraction() {
            var now = Date.now();
            if (now - lastTouch < 350) { return; }
            lastTouch = now;
            post({ type: "NIGHTFLIX_INTERACTION" });
        }
        document.addEventListener("touchstart", reportInteraction, { capture: true, passive: true });
        document.addEventListener("mousedown", reportInteraction, { capture: true, passive: true });
    })();
    """

    /// Works around an embed-player quirk: when the embed is opened with a resume start
    /// time (`startAt`, or `progress` for Videasy-style providers), the player can
    /// re-apply that exact seek on *every* playback tick, which snaps the video back and
    /// makes it loop on the resume second.
    ///
    /// We intercept the `<video>` element's `currentTime` setter and only honor a seek
    /// to the resume value when it's a genuine (re)start:
    ///   * the first resume after load, and
    ///   * after a real jump back toward the start — e.g. iOS reloads the HLS media and
    ///     resets to 0:00 when handing off to the native full-screen player.
    /// The per-tick repeats (which arrive while playback is already at/after the resume
    /// point) are ignored, so playback runs forward normally. Ordinary playback,
    /// scrubbing and ±10s skips are untouched — they never seek to the exact resume value.
    private static let resumeLoopGuardScript = """
    (function () {
        var params = new URLSearchParams(window.location.search);
        var raw = params.get("startAt") || params.get("progress");
        var resumeTime = raw ? parseFloat(raw) : NaN;
        if (!(resumeTime > 0)) { return; }

        var proto = window.HTMLMediaElement && HTMLMediaElement.prototype;
        var descriptor = proto && Object.getOwnPropertyDescriptor(proto, "currentTime");
        if (!descriptor || !descriptor.get || !descriptor.set) { return; }

        function guard(video) {
            if (!video || video.__nightflixResumeGuarded) { return; }
            video.__nightflixResumeGuarded = true;

            var furthest = 0;        // high-water mark of real playback progress
            var everResumed = false; // has the initial resume seek been applied?

            video.addEventListener("timeupdate", function () {
                var t = descriptor.get.call(video);
                if (t > furthest) { furthest = t; }
            });

            Object.defineProperty(video, "currentTime", {
                configurable: true,
                get: function () { return descriptor.get.call(this); },
                set: function (value) {
                    if (value === resumeTime) {
                        var current = descriptor.get.call(this);
                        if (!everResumed) {
                            everResumed = true;
                            descriptor.set.call(this, Math.max(resumeTime, furthest));
                            return;
                        }
                        // Only re-seek after a real jump back toward the start
                        // (e.g. native full-screen reload), not the buggy repeats.
                        if (current < furthest - 5) {
                            descriptor.set.call(this, Math.max(resumeTime, furthest));
                        }
                        return;
                    }
                    descriptor.set.call(this, value);
                }
            });
        }

        function guardAll() {
            var videos = document.getElementsByTagName("video");
            for (var i = 0; i < videos.length; i++) { guard(videos[i]); }
        }

        guardAll();
        if (window.MutationObserver) {
            new MutationObserver(guardAll).observe(document.documentElement, {
                childList: true,
                subtree: true
            });
        } else {
            var interval = setInterval(guardAll, 200);
            setTimeout(function () { clearInterval(interval); }, 30000);
        }
    })();
    """

    /// Breaks the WKWebView → configuration → userContentController → handler retain
    /// cycle by holding the real handler weakly.
    final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var delegate: WKScriptMessageHandler?

        init(_ delegate: WKScriptMessageHandler) {
            self.delegate = delegate
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            delegate?.userContentController(userContentController, didReceive: message)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        private let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "NightFlix",
            category: "Player"
        )
        @Binding private var isLoading: Bool
        @Binding private var errorMessage: String?
        var onMessage: ((PlayerBridgeMessage) -> Void)?
        let airPlaySession: AirPlayPlaybackSession
        private var requestedURL: URL?
        private var requestedReloadToken: Int?
        private var loadTimeoutWorkItem: DispatchWorkItem?
        private var loadGeneration = 0
        /// The provider's "brand" label, used to keep new-window player links in this
        /// WebView without opening unrelated pop-ups.
        private var allowedBrandLabel: String?

        init(
            isLoading: Binding<Bool>,
            errorMessage: Binding<String?>,
            onMessage: ((PlayerBridgeMessage) -> Void)?,
            airPlaySession: AirPlayPlaybackSession
        ) {
            _isLoading = isLoading
            _errorMessage = errorMessage
            self.onMessage = onMessage
            self.airPlaySession = airPlaySession
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard let bridgeMessage = PlayerBridgeMessage(payload: message.body) else { return }

            DispatchQueue.main.async { [weak self] in
                self?.onMessage?(bridgeMessage)
            }
        }

        func load(_ url: URL, reloadToken: Int, in webView: WKWebView) {
            guard requestedURL != url || requestedReloadToken != reloadToken else { return }

            requestedURL = url
            requestedReloadToken = reloadToken
            allowedBrandLabel = Self.brandLabel(of: url.host)
            updateState(isLoading: true, errorMessage: nil)
            scheduleLoadTimeout()
            webView.load(URLRequest(url: url))
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            updateState(isLoading: true, errorMessage: nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            cancelLoadTimeout()
            updateState(isLoading: false)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Providers may open the actual player in a new window or redirect the
            // main frame to a different host. Reuse this WebView for same-provider
            // pop-ups; allow normal main-frame redirects so provider handoffs can work.
            if navigationAction.targetFrame == nil {
                guard let url = navigationAction.request.url,
                      url.scheme?.lowercased() == "https",
                      let allowedBrandLabel,
                      Self.brandLabel(of: url.host) == allowedBrandLabel else {
                    logger.info("Blocked an unrelated or non-HTTPS player pop-up.")
                    decisionHandler(.cancel)
                    return
                }
            }

            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard navigationAction.targetFrame == nil,
                  let url = navigationAction.request.url,
                  url.scheme?.lowercased() == "https",
                  let allowedBrandLabel,
                  Self.brandLabel(of: url.host) == allowedBrandLabel else {
                return nil
            }

            webView.load(navigationAction.request)
            return nil
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleLoadFailure(error, in: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleLoadFailure(error, in: webView)
        }

        private func handleLoadFailure(_ error: Error, in webView: WKWebView) {
            guard !error.isNonFatalWebKitNavigationFailure else {
                if !webView.isLoading {
                    cancelLoadTimeout()
                }
                updateState(isLoading: webView.isLoading)
                return
            }

            cancelLoadTimeout()
            logger.error("The provider player failed to load: \(error.localizedDescription, privacy: .private)")
            updateState(isLoading: false, errorMessage: Self.userFacingMessage(for: error))
        }

        private func scheduleLoadTimeout() {
            cancelLoadTimeout()
            let generation = loadGeneration
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.logger.error("The provider player did not finish loading before the timeout.")
                self.updateState(
                    isLoading: false,
                    errorMessage: "The player is taking too long to load. Check your connection or try again."
                )
            }
            loadTimeoutWorkItem = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)
        }

        func cancelLoadTimeout() {
            loadGeneration += 1
            loadTimeoutWorkItem?.cancel()
            loadTimeoutWorkItem = nil
        }

        private static func userFacingMessage(for error: Error) -> String {
            let nsError = error as NSError
            guard nsError.domain == NSURLErrorDomain else {
                return "The provider couldn't load the player. Try again or choose another provider."
            }

            switch nsError.code {
            case URLError.Code.notConnectedToInternet.rawValue,
                 URLError.Code.networkConnectionLost.rawValue,
                 URLError.Code.cannotFindHost.rawValue,
                 URLError.Code.cannotConnectToHost.rawValue:
                return "Check your internet connection and try again."
            case URLError.Code.timedOut.rawValue:
                return "The provider took too long to respond. Try again."
            default:
                return "The provider couldn't load the player. Try again or choose another provider."
            }
        }

        private func updateState(isLoading newIsLoading: Bool? = nil, errorMessage newErrorMessage: String? = nil) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }

                if let newIsLoading {
                    self.isLoading = newIsLoading
                }

                self.errorMessage = newErrorMessage
            }
        }

        /// The label just left of the top-level domain: `vidfast` for `vidfast.vc` or
        /// `www.vidfast.pro`, `videasy` for `player.videasy.net`.
        private static func brandLabel(of host: String?) -> String? {
            guard let host else { return nil }

            let labels = host.lowercased().split(separator: ".")
            guard labels.count >= 2 else { return labels.first.map(String.init) }

            return String(labels[labels.count - 2])
        }
    }
}

private extension Error {
    var isNonFatalWebKitNavigationFailure: Bool {
        let error = self as NSError

        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
            return true
        }

        // 102 = "Frame load interrupted" (e.g. a navigation we cancelled above).
        return error.domain == "WebKitErrorDomain" && error.code == 102
    }
}
