import UIKit
import Capacitor
import SafariServices
import AuthenticationServices
import StoreKit
import UserNotifications
import AVFoundation
import WebKit
import Network

/// Ana görünüm (Main.storyboard): sol kenardan kaydırarak geri / sağdan ileri gitme açık,
/// Safari'deki gibi. Uygulama içi sayfa geçişleri de tarayıcı geçmişine yazıldığından hareket onları izler.
class MainViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        super.capacitorDidLoad()
        webView?.allowsBackForwardNavigationGestures = true
        // ortak sepet: uygulama içi mağaza tarayıcısı (aşağıda StyleShopPlugin)
        bridge?.registerPluginInstance(StyleShopPlugin())
        // yerel Apple ile giriş (aşağıda StyleAuthPlugin)
        bridge?.registerPluginInstance(StyleAuthPlugin())
        // Styleland Plus aboneliği — App Store uygulama içi satın alma (aşağıda StyleStorePlugin)
        // Satış açılana kadar pakete girmez (App Store 2.5.19: gizli/uykuda özellik yok). Açmak için: derleme ayarı
        // SWIFT_ACTIVE_COMPILATION_CONDITIONS'a STYLELAND_PLUS ekle ve inceleme notunu güncelle.
        #if STYLELAND_PLUS
        bridge?.registerPluginInstance(StyleStorePlugin())
        #endif
        // uygulama kapalıyken bildirim — Apple Push (aşağıda StylePushPlugin)
        bridge?.registerPluginInstance(StylePushPlugin())
        // sesli arama: ahize / hoparlör, çalan arama bildirimini kaldırma (aşağıda StyleCallPlugin)
        bridge?.registerPluginInstance(StyleCallPlugin())
        // "uygulamanı güncelle" uyarısı: yüklü sürüm + App Store'u açma (aşağıda StyleAppPlugin)
        bridge?.registerPluginInstance(StyleAppPlugin())
        // "Bağlantı yok" ekranı yalnız gerçekten ulaşılamıyorsa (aşağıda ResilientNavigation)
        if let wv = webView, let inner = wv.navigationDelegate {
            resilient.attach(webView: wv, inner: inner, offlineURL: bridge?.config.errorPathURL)
        }
    }

    private let resilient = ResilientNavigation()
}

/// Sayfa yükleme hatalarını ayıklar; "Bağlantı yok" ekranı yalnız gerçekten ulaşılamadığında çıkar.
///
/// Capacitor her ana sayfa yükleme hatasında hata sayfasını (mobile-shell/index.html) açıyordu. Bunlar arasında
/// internetle ilgisi olmayanlar da var: başka bir yükleme başladığı için iptal edilen istek (NSURLErrorCancelled:
/// açılışta bildirime / Google dönüşüne gitmek, kaydırarak geri gitmek, hızlı iki dokunuş), yanıt politikasıyla
/// kesilen yükleme (WebKit 102). Zayıf çekimde tek bir zaman aşımı da kullanıcıyı hemen bu ekrana atıyordu.
/// Burada:
///  - iptal / politika kesintileri yok sayılır (yeni yükleme zaten sürüyor),
///  - telefonda ağ varsa aynı sayfa sessizce 0,3 / 1,5 / 4 sn arayla yeniden denenir; ekran ancak sonra açılır,
///  - telefonda ağ yoksa ekran hemen açılır, ağ gelince (NWPathMonitor) ya da uygulama öne gelince kaldığı sayfa açılır,
///  - sunucu geçici hata verirse (502/503/504, Cloudflare 52x) GET sayfası iki kez daha istenir,
///  - ekran açıkken yapılan açılış denemesi düşerse sayfaya haber verilir (window.slNavFailed), takılı kalmaz.
/// Capacitor'ın kendi gezinme temsilcisi (WebViewDelegationHandler) diğer her şey için aynen çalışır.
/// Android karşılığı: ResilientWebViewClient.java
final class ResilientNavigation: NSObject, WKNavigationDelegate {
    private weak var inner: WKNavigationDelegate?
    private weak var webView: WKWebView?
    private var offlineURL: URL?
    private let home = URL(string: "https://styleland.com.tr/")!
    private static let retryDelays: [TimeInterval] = [0.3, 1.5, 4]
    private static let serverRetryDelays: [TimeInterval] = [1, 3]
    private static let transientStatus: Set<Int> = [502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530]
    private var failures = 0
    private var serverRetries = 0
    /// kullanıcının açmak istediği (ya da en son açık) sayfa — ekran bu adrese döner
    private var target: URL?
    private var lastMainGET: URL?
    private var pending: DispatchWorkItem?
    private let monitor = NWPathMonitor()
    private var pathOK = true

    func attach(webView: WKWebView, inner: WKNavigationDelegate, offlineURL: URL?) {
        self.inner = inner
        self.webView = webView
        self.offlineURL = offlineURL
        webView.navigationDelegate = self
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            DispatchQueue.main.async { self?.pathChanged(ok) }
        }
        monitor.start(queue: DispatchQueue(label: "app.styleland.path"))
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    deinit { monitor.cancel() }

    // Burada yazılmayan her temsilci yöntemi Capacitor'ınkine gider
    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (inner?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let inner = inner, inner.responds(to: aSelector) { return inner }
        return super.forwardingTarget(for: aSelector)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url, isWeb(url) {
            lastMainGET = (navigationAction.request.httpMethod ?? "GET") == "GET" ? url : nil
            if isOurs(url) { target = url }
        }
        if let capacitor = inner as? WebViewDelegationHandler {
            capacitor.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse,
           let url = http.url, isOurs(url), url == lastMainGET,
           Self.transientStatus.contains(http.statusCode), serverRetries < Self.serverRetryDelays.count {
            let delay = Self.serverRetryDelays[serverRetries]
            serverRetries += 1
            decisionHandler(.cancel) // kesilen yükleme (WebKit 102) aşağıda yok sayılır
            schedule(after: delay) { [weak self] in self?.webView?.load(URLRequest(url: url)) }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url, isWeb(url) {
            failures = 0
            serverRetries = 0
        }
        (inner as? WebViewDelegationHandler)?.webView(webView, didFinish: navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handle(webView, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handle(webView, error)
    }

    // MARK: Karar

    private func handle(_ webView: WKWebView, _ error: Error) {
        let ns = error as NSError
        // başka bir yükleme başladı / yanıt politikasıyla kesildi / iOS gösteremiyor: internetle ilgisi yok
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && [101, 102, 204].contains(ns.code) { return }
        let failed = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? lastMainGET
        if let f = failed, !isWeb(f) { return } // yerel sayfa
        if let f = failed, isOurs(f) { target = f }
        if showingOffline(webView) {
            // ekrandaki açılış denemesi düştü: sayfa kendi aralığıyla yeniden dener
            webView.evaluateJavaScript("window.slNavFailed && window.slNavFailed()", completionHandler: nil)
            return
        }
        // yalnız GET sayfa yeniden istenir (form gönderimi tekrarlanmaz); hiç sayfa açılmadıysa hedef sayfa
        let retry: URL? = (failed != nil && failed == lastMainGET) ? failed : (webView.url == nil ? (target ?? home) : nil)
        guard pathOK, failures < Self.retryDelays.count, let retry = retry else {
            showOffline()
            return
        }
        let delay = Self.retryDelays[failures]
        failures += 1
        schedule(after: delay) { [weak self] in self?.webView?.load(URLRequest(url: retry)) }
    }

    private func pathChanged(_ ok: Bool) {
        let cameBack = ok && !pathOK
        pathOK = ok
        guard let wv = webView, showingOffline(wv) else { return }
        if cameBack {
            schedule(after: 0.5) { [weak self] in self?.openTarget() }
        } else if !ok {
            // ekrandaki yazı "Bağlantı yok" olsun
            wv.evaluateJavaScript("window.dispatchEvent(new Event('offline'))", completionHandler: nil)
        }
    }

    @objc private func becameActive() {
        guard let wv = webView else { return }
        if showingOffline(wv), pathOK { openTarget() }
        else if wv.url == nil, !wv.isLoading { wv.load(URLRequest(url: target ?? home)) } // boş kalmasın
    }

    private func openTarget() {
        guard let wv = webView, showingOffline(wv), !wv.isLoading else { return }
        failures = 0
        wv.load(URLRequest(url: target ?? home))
    }

    private func showOffline() {
        pending?.cancel()
        failures = 0
        guard let wv = webView, let base = offlineURL,
              var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        c.queryItems = [URLQueryItem(name: "u", value: (target ?? home).absoluteString),
                        URLQueryItem(name: "net", value: pathOK ? "1" : "0")]
        if let url = c.url { wv.load(URLRequest(url: url)) }
    }

    private func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        pending?.cancel()
        let item = DispatchWorkItem(block: work)
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func showingOffline(_ wv: WKWebView) -> Bool {
        guard let url = wv.url, let base = offlineURL else { return false }
        return url.scheme == base.scheme && url.host == base.host && url.path == base.path
    }

    private func isWeb(_ url: URL) -> Bool { url.scheme == "https" || url.scheme == "http" }

    private func isOurs(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "styleland.com.tr" || url.host == "www.styleland.com.tr")
    }
}

/// Güncelleme uyarısı için yüklü sürüm. Web karşılığı: src/lib/app-update.ts + src/components/app-update-prompt.tsx.
/// Bu eklentiyi taşıyan ilk sürüm sitede APP_UPDATE.ios.nativeVersionSince olarak yazılı; eklentisiz kabuk ondan eski sayılır.
@objc(StyleAppPlugin)
public class StyleAppPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "StyleAppPlugin"
    public let jsName = "StyleApp"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "info", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openStore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "review", returnType: CAPPluginReturnPromise),
    ]

    /// App Store'un kendi puan penceresi (ne zaman sorulacağı: src/lib/app-review.ts). Çıkıp çıkmayacağına iOS karar verir.
    @objc func review(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else {
                call.reject("Uygulama önde değil")
                return
            }
            if #available(iOS 16.0, *) {
                AppStore.requestReview(in: scene)
            } else {
                SKStoreReviewController.requestReview(in: scene)
            }
            call.resolve()
        }
    }

    @objc func info(_ call: CAPPluginCall) {
        let b = Bundle.main.infoDictionary
        guard let version = b?["CFBundleShortVersionString"] as? String else {
            call.reject("Sürüm okunamadı")
            return
        }
        call.resolve(["version": version, "build": (b?["CFBundleVersion"] as? String) ?? ""])
    }

    /// Yalnızca apps.apple.com adresleri: App Store uygulamasında açılır.
    @objc func openStore(_ call: CAPPluginCall) {
        guard let s = call.getString("url"), let url = URL(string: s), url.scheme == "https", url.host == "apps.apple.com" else {
            call.reject("Geçersiz App Store adresi")
            return
        }
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
                ok ? call.resolve() : call.reject("App Store açılamadı")
            }
        }
    }
}

/// Uygulama kapalıyken bildirim (APNs). Web karşılığı: src/lib/push-client.ts → /api/push; gönderen: src/lib/server/apns.ts.
/// Cihaz adresi Apple'ın kendi adresi olarak döner: https://api.push.apple.com/3/device/<token>. Bildirimi iOS gösterir.
@objc(StylePushPlugin)
public class StylePushPlugin: CAPPlugin, CAPBridgedPlugin, NotificationHandlerProtocol {
    public let identifier = "StylePushPlugin"
    public let jsName = "StylePush"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "register", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "unregister", returnType: CAPPluginReturnPromise),
    ]
    static weak var shared: StylePushPlugin?
    /// Yalnız ana iş parçacığında okunur/yazılır
    private var pending: CAPPluginCall?

    override public func load() {
        Self.shared = self
        bridge?.notificationRouter.pushNotificationHandler = self
        CallNotifications.registerCategory()
        // uygulama kapalıyken bildirime dokunulduysa (CallNotifications erken yakaladı) şimdi işlenir
        if let r = CallNotifications.takePending() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.didReceive(response: r) }
        }
    }

    @objc func status(_ call: CAPPluginCall) {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let p: String
            switch s.authorizationStatus {
            case .notDetermined: p = "prompt"
            case .denied: p = "denied"
            default: p = "granted"
            }
            call.resolve(["permission": p])
        }
    }

    /// İzin penceresini yalnız ilk seferde iOS gösterir; izin varsa sessizce güncel adresi döndürür.
    @objc func register(_ call: CAPPluginCall) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                guard granted else {
                    call.resolve(["permission": "denied"])
                    return
                }
                self.pending?.reject("Yeni kayıt başladı")
                self.pending = call
                UIApplication.shared.registerForRemoteNotifications()
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                    guard let self = self, let p = self.pending, p === call else { return }
                    self.pending = nil
                    p.reject("Bildirim kaydı yapılamadı: zaman aşımı")
                }
            }
        }
    }

    @objc func unregister(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            UIApplication.shared.unregisterForRemoteNotifications()
            call.resolve()
        }
    }

    func registered(_ token: Data) {
        #if DEBUG
        let host = "api.sandbox.push.apple.com"
        #else
        let host = "api.push.apple.com"
        #endif
        let hex = token.map { String(format: "%02x", $0) }.joined()
        finish("https://\(host)/3/device/", hex, tries: 12)
    }

    /// Arama hattı adresi (PushKit) bildirim adresinden birkaç an sonra gelebilir: en çok 3 sn beklenir.
    private func finish(_ base: String, _ hex: String, tries: Int) {
        guard let call = pending else { return }
        if CallEngine.available, CallEngine.shared.voipToken == nil, tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                if self?.pending === call { self?.finish(base, hex, tries: tries - 1) }
            }
            return
        }
        var out = ["permission": "granted", "endpoint": base + hex]
        if CallEngine.available, let v = CallEngine.shared.voipToken { out["voip"] = base + v + "?voip" }
        call.resolve(out)
        pending = nil
    }

    func failed(_ error: Error) {
        pending?.reject("Bildirim kaydı yapılamadı: \(error.localizedDescription)")
        pending = nil
    }

    /// Uygulama ekrandayken: sayaçlar tazelenir; aramada uygulamanın kendi arama ekranı çalar, ayrıca bildirim çıkmaz.
    public func willPresent(notification: UNNotification) -> UNNotificationPresentationOptions {
        DispatchQueue.main.async { self.bridge?.triggerWindowJSEvent(eventName: "styleland:refresh") }
        if notification.request.content.userInfo["kind"] as? String == "call" { return [] }
        return [.banner, .list, .sound]
    }

    /// Bildirime dokunuldu → ilgili sayfa. Gelen aramada Cevapla sayfayı açıp aramayı yanıtlar (?yanit=ac),
    /// Reddet uygulamayı açmadan reddeder (CallNotifications.decline).
    public func didReceive(response: UNNotificationResponse) {
        if response.actionIdentifier == CallNotifications.declineAction {
            CallNotifications.decline(response.notification.request.content.userInfo)
            return
        }
        guard let url = Self.target(response), let webView = bridge?.webView else { return }
        DispatchQueue.main.async { webView.load(URLRequest(url: url)) }
    }

    /// Yalnız site içi yol kabul edilir.
    static func target(_ response: UNNotificationResponse) -> URL? {
        let answer = response.actionIdentifier == CallNotifications.answerAction
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier || answer,
              let path = response.notification.request.content.userInfo["url"] as? String,
              path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"), path.count <= 1000
        else { return nil }
        let full = answer ? path + (path.contains("?") ? "&" : "?") + "yanit=ac" : path
        return URL(string: "https://styleland.com.tr" + full)
    }
}

/// Gelen sesli arama bildirimi: Reddet / Cevapla düğmeleri (sunucu: src/lib/server/apns.ts → category STYLELAND_CALL).
/// Reddet uygulamayı açmadan POST /api/calls/decline gönderir; oturum çerezi uygulamanın web deposundan alınır, istek
/// yalnız sitenin kendi adresine gider. Ağ yoksa arama 45 sn sonra kendiliğinden düşer.
final class CallNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let category = "STYLELAND_CALL"
    static let answerAction = "CALL_ANSWER"
    static let declineAction = "CALL_DECLINE"
    static let early = CallNotifications()
    private static var pending: UNNotificationResponse?

    static func registerCategory() {
        let answer = UNNotificationAction(identifier: answerAction, title: "Cevapla", options: [.foreground])
        let decline = UNNotificationAction(identifier: declineAction, title: "Reddet", options: [.destructive])
        let cat = UNNotificationCategory(identifier: category, actions: [answer, decline], intentIdentifiers: [], options: [])
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            var all = existing.filter { $0.identifier != category }
            all.insert(cat)
            center.setNotificationCategories(all)
        }
    }

    /// Uygulama açılırken (Capacitor kendi temsilcisini sonra kurar) gelen yanıt kaybolmasın.
    static func takePending() -> UNNotificationResponse? {
        let r = pending
        pending = nil
        return r
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == Self.declineAction {
            Self.decline(response.notification.request.content.userInfo, done: completionHandler)
            return
        }
        if let plugin = StylePushPlugin.shared { plugin.didReceive(response: response) } else { Self.pending = response }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(notification.request.content.userInfo["kind"] as? String == "call" ? [] : [.banner, .list, .sound])
    }

    static func callId(_ info: [AnyHashable: Any]) -> String? {
        guard let id = info["callId"] as? String, id.count == 36,
              id.range(of: "^[0-9a-fA-F-]{36}$", options: .regularExpression) != nil else { return nil }
        return id
    }

    static func decline(_ info: [AnyHashable: Any], done: (() -> Void)? = nil) {
        guard let id = callId(info), let url = URL(string: "https://styleland.com.tr/api/calls/decline") else {
            done?()
            return
        }
        removeDelivered(id)
        DispatchQueue.main.async {
            var task = UIBackgroundTaskIdentifier.invalid
            task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
            let finish = {
                done?()
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                var req = URLRequest(url: url, timeoutInterval: 8)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let mine = cookies.filter { $0.domain.hasSuffix("styleland.com.tr") }
                for (k, v) in HTTPCookie.requestHeaderFields(with: mine) { req.setValue(v, forHTTPHeaderField: k) }
                req.httpBody = try? JSONSerialization.data(withJSONObject: ["id": id])
                URLSession.shared.dataTask(with: req) { _, _, _ in DispatchQueue.main.async(execute: finish) }.resume()
            }
        }
    }

    static func removeDelivered(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let ids = list.filter {
                $0.request.content.threadIdentifier == "call-" + id || ($0.request.content.userInfo["callId"] as? String) == id
            }.map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
}

/// Sesli arama sırasında telefon gibi: "Hoparlör" sesi hoparlöre alır, kapalıyken ses ahizeden gelir ve telefon kulağa
/// yaklaşınca ekran kararır. Web karşılığı: src/lib/call-client.ts (Capacitor.Plugins.StyleCall).
@objc(StyleCallPlugin)
public class StyleCallPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "StyleCallPlugin"
    public let jsName = "StyleCall"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "start", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setSpeaker", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "dismiss", returnType: CAPPluginReturnPromise),
    ] + (CallEngine.available ? [
        // aramayı uygulama yürütür (CallEngine.swift); sayfa bu yöntemler varsa yalnız ekran olur
        CAPPluginMethod(name: "engine", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "prepare", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "begin", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "incoming", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "hangup", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setMuted", returnType: CAPPluginReturnPromise),
    ] : [])
    static weak var shared: StyleCallPlugin?
    private var speaker = false
    private var active = false

    override public func load() { Self.shared = self }

    /// Arama durumu sayfaya: window "styleland:call" (src/lib/call-client.ts → bindEngine)
    func emit(_ state: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: state), let s = String(data: d, encoding: .utf8) else { return }
        bridge?.triggerWindowJSEvent(eventName: "styleland:call", data: s)
    }

    @objc func engine(_ call: CAPPluginCall) {
        DispatchQueue.main.async { call.resolve(CallEngine.shared.state) }
    }

    @objc func prepare(_ call: CAPPluginCall) {
        AVAudioSession.sharedInstance().requestRecordPermission { ok in call.resolve(["mic": ok]) }
    }

    @objc func begin(_ call: CAPPluginCall) {
        guard let info = (call.getObject("call")).flatMap({ CallEngine.Info($0) }), let token = call.getString("token") else {
            call.reject("Arama başlatılamadı")
            return
        }
        let ice = call.getArray("ice") ?? []
        let log = call.getString("logToken") ?? ""
        DispatchQueue.main.async {
            if CallEngine.shared.beginOutgoing(info, token: token, iceList: ice, logToken: log) { call.resolve() } else { call.reject("Şu an başka bir görüşmedesin") }
        }
    }

    @objc func incoming(_ call: CAPPluginCall) {
        guard let info = (call.getObject("call")).flatMap({ CallEngine.Info($0) }) else {
            call.reject("Geçersiz arama")
            return
        }
        let answer = call.getBool("answer") ?? false
        DispatchQueue.main.async {
            CallEngine.shared.incomingFromPage(info, answer: answer)
            call.resolve()
        }
    }

    @objc func hangup(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            CallEngine.shared.hangup()
            call.resolve()
        }
    }

    @objc func setMuted(_ call: CAPPluginCall) {
        let on = call.getBool("on") ?? false
        DispatchQueue.main.async {
            CallEngine.shared.setMuted(on)
            call.resolve()
        }
    }

    @objc func start(_ call: CAPPluginCall) {
        let on = call.getBool("speaker") ?? false
        DispatchQueue.main.async {
            self.active = true
            self.route(on)
            call.resolve(["speaker": self.speaker, "active": true])
        }
    }

    @objc func setSpeaker(_ call: CAPPluginCall) {
        let on = call.getBool("on") ?? false
        DispatchQueue.main.async {
            if CallEngine.shared.busy { return call.resolve(["speaker": CallEngine.shared.setSpeaker(on), "active": true]) }
            self.active = true
            self.route(on)
            call.resolve(["speaker": self.speaker, "active": true])
        }
    }

    @objc func stop(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if self.active {
                // sonraki sesler (video, bildirim) görüşme modunda kalmasın
                let s = AVAudioSession.sharedInstance()
                try? s.overrideOutputAudioPort(.none)
                try? s.setActive(false, options: .notifyOthersOnDeactivation)
                try? s.setCategory(.ambient)
            }
            self.active = false
            self.speaker = false
            UIDevice.current.isProximityMonitoringEnabled = false
            call.resolve(["speaker": false, "active": false])
        }
    }

    @objc func dismiss(_ call: CAPPluginCall) {
        if let id = CallNotifications.callId(["callId": call.getString("id") ?? ""]) { CallNotifications.removeDelivered(id) }
        call.resolve()
    }

    private func route(_ on: Bool) {
        let s = AVAudioSession.sharedInstance()
        // WebKit görüşme sesini "defaultToSpeaker" ile açar: yalnız override(.none) ahizeye geçirmez. Kategori bu seçenek
        // olmadan yeniden kurulur; mixWithOthers sayesinde WebKit'in süren görüşme sesi kesilmez.
        try? s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .mixWithOthers])
        try? s.setActive(true)
        try? s.overrideOutputAudioPort(on ? .speaker : .none)
        speaker = on
        // ahizedeyken kulağa yaklaşınca ekran kararır (yanak düğmelere basmasın)
        UIDevice.current.isProximityMonitoringEnabled = !on
    }
}

#if STYLELAND_PLUS
/// Styleland Plus — StoreKit 2 abonelik satın alma. Web karşılığı: src/lib/store-client.ts → /api/subscription/apple.
/// Ödeme tamamen App Store'da olur; uygulama yalnız Apple'ın imzaladığı işlemi (JWS) sunucuya iletir, sunucu imzayı
/// Apple köküne kadar doğrular. Ürünler: app.styleland.social.plus.monthly / .yearly (App Store Connect → Abonelikler).
@objc(StyleStorePlugin)
public class StyleStorePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "StyleStorePlugin"
    public let jsName = "StyleStore"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "products", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "purchase", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "restore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "entitlements", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "manage", returnType: CAPPluginReturnPromise),
    ]
    private var updates: Task<Void, Never>?

    /// Uygulama dışında tamamlanan işlemler (yenileme, "Satın almayı sor" onayı, iade) burada kapanır ve sayfaya bildirilir.
    override public func load() {
        updates = Task.detached { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let t) = result { await t.finish() }
                self?.notifyListeners("transaction", data: ["jws": result.jwsRepresentation])
            }
        }
    }

    deinit { updates?.cancel() }

    /// Mağazanın yerel fiyatları: { ids: [...] } → { products: [{ id, price }] }
    @objc func products(_ call: CAPPluginCall) {
        let ids = call.getArray("ids", String.self) ?? []
        Task {
            do {
                let list = try await Product.products(for: ids)
                call.resolve(["products": list.map { ["id": $0.id, "price": $0.displayPrice] }])
            } catch {
                call.reject(error.localizedDescription)
            }
        }
    }

    /// { id } → { transactions: [jws] } | { cancelled: true } | { pending: true }
    @objc func purchase(_ call: CAPPluginCall) {
        guard let id = call.getString("id"), id.hasPrefix("app.styleland.social.plus.") else {
            call.reject("Geçersiz ürün")
            return
        }
        Task {
            do {
                guard let product = try await Product.products(for: [id]).first else {
                    call.reject("Abonelik App Store'da şu an bulunamadı. Biraz sonra tekrar dener misin?")
                    return
                }
                let result = try await product.purchase()
                switch result {
                case .success(let verification):
                    if case .verified(let t) = verification { await t.finish() }
                    call.resolve(["transactions": [verification.jwsRepresentation]])
                case .userCancelled:
                    call.resolve(["cancelled": true])
                case .pending:
                    call.resolve(["pending": true])
                @unknown default:
                    call.resolve(["cancelled": true])
                }
            } catch {
                call.reject(error.localizedDescription)
            }
        }
    }

    /// "Satın alımları geri yükle": App Store ile eşitler (gerekirse Apple Kimliği sorar), geçerli abonelikleri döndürür.
    @objc func restore(_ call: CAPPluginCall) {
        Task {
            try? await AppStore.sync()
            call.resolve(["transactions": await Self.current()])
        }
    }

    /// Sessiz eşitleme (açılışta): yalnız cihazdaki geçerli abonelikler, hiçbir pencere açmaz.
    @objc func entitlements(_ call: CAPPluginCall) {
        Task { call.resolve(["transactions": await Self.current()]) }
    }

    private static func current() async -> [String] {
        var out: [String] = []
        for await r in Transaction.currentEntitlements { out.append(r.jwsRepresentation) }
        return out
    }

    /// Apple'ın abonelik yönetimi/iptal penceresi.
    @objc func manage(_ call: CAPPluginCall) {
        Task { @MainActor in
            if let scene = self.bridge?.viewController?.view.window?.windowScene {
                try? await AppStore.showManageSubscriptions(in: scene)
            } else if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
                await UIApplication.shared.open(url)
            }
            call.resolve()
        }
    }
}
#endif

/// Yerel "Apple ile giriş" (iPhone'un kendi penceresi, Face ID). Web karşılığı: src/components/oauth-buttons.tsx →
/// /api/auth/oauth/apple/native. Sunucu nonce verir; Apple'ın authorizationCode'u sunucuda paket kimliğiyle takas edilir.
@objc(StyleAuthPlugin)
public class StyleAuthPlugin: CAPPlugin, CAPBridgedPlugin, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding, ASWebAuthenticationPresentationContextProviding {
    public let identifier = "StyleAuthPlugin"
    public let jsName = "StyleAuth"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "appleSignIn", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "googleSignIn", returnType: CAPPluginReturnPromise),
    ]
    private var pending: CAPPluginCall?
    private var webSession: ASWebAuthenticationSession?

    /// Google ile giriş (1.0.3): Safari uygulamasına çıkmadan, uygulamanın üstünde açılan sistem giriş penceresi
    /// (ASWebAuthenticationSession — App Store 4.0). Google, WebView içinde girişe izin vermez. Pencere yalnız
    /// accounts.google.com ile başlar; Styleland sunucusu sonunda app.styleland.social://oauth/google?state&code
    /// adresine yönlendirince pencere kapanır ve adres web tarafına döner (oauth-buttons.tsx → callback, resume=ios).
    @objc func googleSignIn(_ call: CAPPluginCall) {
        guard let raw = call.getString("url"), let url = URL(string: raw), url.scheme == "https", url.host == "accounts.google.com" else {
            call.reject("geçersiz adres")
            return
        }
        DispatchQueue.main.async {
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "app.styleland.social") { [weak self] callback, error in
                self?.webSession = nil
                if let callback = callback {
                    call.resolve(["url": callback.absoluteString])
                } else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    call.reject("canceled")
                } else {
                    call.reject(error?.localizedDescription ?? "Google girişi tamamlanmadı")
                }
            }
            session.presentationContextProvider = self
            // Safari çerezleri paylaşılır: kullanıcı Safari'de Google'a girmişse hesabını hazır bulur
            session.prefersEphemeralWebBrowserSession = false
            self.webSession = session
            if !session.start() {
                self.webSession = nil
                call.reject("Google girişi başlatılamadı")
            }
        }
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        bridge?.viewController?.view.window ?? ASPresentationAnchor()
    }

    @objc func appleSignIn(_ call: CAPPluginCall) {
        guard let nonce = call.getString("nonce"), !nonce.isEmpty else {
            call.reject("nonce yok")
            return
        }
        DispatchQueue.main.async {
            self.pending = call
            let request = ASAuthorizationAppleIDProvider().createRequest()
            request.requestedScopes = [.fullName, .email]
            request.nonce = nonce
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()
        }
    }

    public func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        bridge?.viewController?.view.window ?? ASPresentationAnchor()
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let call = pending else { return }
        pending = nil
        guard let cred = authorization.credential as? ASAuthorizationAppleIDCredential,
              let data = cred.authorizationCode, let code = String(data: data, encoding: .utf8)
        else {
            call.reject("Apple kodu alınamadı")
            return
        }
        call.resolve([
            "code": code,
            "givenName": cred.fullName?.givenName ?? "",
            "familyName": cred.fullName?.familyName ?? "",
        ])
    }

    public func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        guard let call = pending else { return }
        pending = nil
        if let e = error as? ASAuthorizationError, e.code == .canceled {
            call.reject("canceled")
        } else {
            call.reject(error.localizedDescription)
        }
    }
}

/// Ortak sepet — uygulama içi mağaza tarayıcısı (SFSafariViewController). Paylaş menüsünde "Styleland sepetine ekle":
/// iOS o anki sayfanın ADRESİNİ verir (çerez/oturum/şifre uygulamaya geçmez); Styleland'in sepet ön izlemesi açılır,
/// kullanıcı onaylamadan kaydedilmez. Web'deki karşılığı: src/lib/native-shop.ts.
@objc(StyleShopPlugin)
public class StyleShopPlugin: CAPPlugin, CAPBridgedPlugin, SFSafariViewControllerDelegate {
    public let identifier = "StyleShopPlugin"
    public let jsName = "StyleShop"
    public let pluginMethods: [CAPPluginMethod] = [CAPPluginMethod(name: "openStore", returnType: CAPPluginReturnPromise)]

    @objc func openStore(_ call: CAPPluginCall) {
        guard let s = call.getString("url"), let url = URL(string: s), url.scheme == "https" else {
            call.reject("Geçersiz mağaza linki")
            return
        }
        DispatchQueue.main.async {
            let vc = SFSafariViewController(url: url)
            vc.delegate = self
            vc.dismissButtonStyle = .close
            self.bridge?.viewController?.present(vc, animated: true)
            call.resolve()
        }
    }

    public func safariViewController(_ controller: SFSafariViewController, activityItemsFor URL: URL, title: String?) -> [UIActivity] {
        return [AddToCartActivity { [weak self, weak controller] link in
            controller?.dismiss(animated: true) { self?.openCart(link) }
        }]
    }

    private func openCart(_ link: URL) {
        var c = URLComponents(string: "https://styleland.com.tr/cart")!
        c.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        if let u = c.url { bridge?.webView?.load(URLRequest(url: u)) }
    }
}

/// Safari görünümünün paylaş menüsündeki "Styleland sepetine ekle" eylemi.
final class AddToCartActivity: UIActivity {
    private let handler: (URL) -> Void
    private var link: URL?
    init(handler: @escaping (URL) -> Void) {
        self.handler = handler
        super.init()
    }
    override var activityTitle: String? { "Styleland sepetine ekle" }
    override var activityImage: UIImage? { UIImage(systemName: "bag.badge.plus") }
    override var activityType: UIActivity.ActivityType? { UIActivity.ActivityType("app.styleland.social.addToCart") }
    override class var activityCategory: UIActivity.Category { .action }
    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { activityItems.contains { $0 is URL } }
    override func prepare(withActivityItems activityItems: [Any]) { link = activityItems.first { $0 is URL } as? URL }
    override func perform() {
        let l = link
        activityDidFinish(true)
        // paylaş menüsü kapanınca Safari görünümünü kapatıp sepete geç
        if let l = l { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.handler(l) } }
    }
}

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Bildirim düğmeleri uygulama kapalıyken de çalışsın: Capacitor kendi temsilcisini kurana dek yanıtları bu tutar
        // (Reddet arka planda işlenir, Cevapla / dokunma StylePushPlugin yüklenince açılır).
        UNUserNotificationCenter.current().delegate = CallNotifications.early
        CallNotifications.registerCategory()
        // gelen arama uygulamayı kapalıyken de uyandırır: arama ekranı (CallKit) ve arama hattı (PushKit) hemen hazır olmalı
        CallEngine.shared.start()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        StylePushPlugin.shared?.registered(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        StylePushPlugin.shared?.failed(error)
    }

    func applicationWillResignActive(_ application: UIApplication) {
        // Sent when the application is about to move from active to inactive state. This can occur for certain types of temporary interruptions (such as an incoming phone call or SMS message) or when the user quits the application and it begins the transition to the background state.
        // Use this method to pause ongoing tasks, disable timers, and invalidate graphics rendering callbacks. Games should use this method to pause the game.
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        // Use this method to release shared resources, save user data, invalidate timers, and store enough application state information to restore your application to its current state in case it is terminated later.
        // If your application supports background execution, this method is called instead of applicationWillTerminate: when the user quits.
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        // Called as part of the transition from the background to the active state; here you can undo many of the changes made on entering the background.
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // Restart any tasks that were paused (or not yet started) while the application was inactive. If the application was previously in the background, optionally refresh the user interface.
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Called when the application is about to terminate. Save data if appropriate. See also applicationDidEnterBackground:.
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration",
                                          sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}
