import UIKit
import Capacitor

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        window = UIWindow(windowScene: windowScene)
        // MainViewController (AppDelegate.swift): yerel eklentiler (StyleShop, StyleAuth) ve kaydırarak geri gitme
        window?.rootViewController = MainViewController()
        window?.makeKeyAndVisible()

        SceneDelegateProxy.shared.scene(scene, willConnectTo: session, options: connectionOptions)
        // uygulama kapalıyken bildirime dokunularak açıldıysa ilgili sayfaya git (StylePushPlugin)
        if let response = connectionOptions.notificationResponse, let url = StylePushPlugin.target(response) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                (self?.window?.rootViewController as? CAPBridgeViewController)?.webView?.load(URLRequest(url: url))
            }
        }
        // uygulama kapalıyken Google dönüş adresiyle açıldıysa
        if let url = connectionOptions.urlContexts.first?.url, Self.isGoogleReturn(url) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.resumeGoogle(url) }
        }
        // uygulama kapalıyken paylaş menüsünden açıldıysa
        if let url = connectionOptions.urlContexts.first?.url, let dest = Self.sharedTarget(url) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.load(dest) }
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        if let url = URLContexts.first?.url, Self.isGoogleReturn(url) {
            resumeGoogle(url)
            return
        }
        if let url = URLContexts.first?.url, let dest = Self.sharedTarget(url) {
            load(dest)
            return
        }
        SceneDelegateProxy.shared.scene(scene, openURLContexts: URLContexts)
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        SceneDelegateProxy.shared.scene(scene, continue: userActivity)
    }

    // MARK: - Paylaş menüsü (StylelandShare/ShareViewController.swift)
    // app.styleland.social://paylas?text=… → sepette ön izleme. Otomatik kayıt yok: kullanıcı onaylar.
    // Adres her zaman Styleland'in sepet sayfasıdır; paylaşılan bağlantı yalnızca metin olarak taşınır.

    static func sharedTarget(_ url: URL) -> URL? {
        guard url.scheme == "app.styleland.social", url.host == "paylas",
              let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "text" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 4000
        else { return nil }
        // "+" ve "&" sunucuda boşluk ya da ayraç sayılmasın
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let q = text.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://styleland.com.tr/cart?text=\(q)")
    }

    private func load(_ url: URL) {
        (window?.rootViewController as? CAPBridgeViewController)?.webView?.load(URLRequest(url: url))
    }

    // MARK: - Google ile giriş dönüşü
    // Google, uygulama içi tarayıcıdan (WebView) girişi engeller. Giriş Safari'de yapılır; Styleland sunucusu kodu
    // app.styleland.social://oauth/google?state=…&code=… adresiyle uygulamaya geri verir. Burada o kod, girişin
    // başladığı WebView'e (state çerezi orada) sunucunun geri dönüş adresiyle yüklenir ve oturum uygulamada açılır.
    // Android karşılığı: MainActivity.java. Sunucu: src/app/api/auth/oauth/[provider]/callback/route.ts (resume=ios).

    static func isGoogleReturn(_ url: URL) -> Bool {
        url.scheme == "app.styleland.social" && url.host == "oauth" && url.path == "/google"
    }

    private func resumeGoogle(_ url: URL) {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let state = items.first(where: { $0.name == "state" })?.value,
              state.range(of: "^ios\\.[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
        else { return }
        let code = items.first(where: { $0.name == "code" })?.value ?? ""
        var target = URLComponents(string: "https://styleland.com.tr/api/auth/oauth/google/callback")!
        target.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "resume", value: "ios"),
        ]
        guard let dest = target.url,
              let bridge = window?.rootViewController as? CAPBridgeViewController,
              let webView = bridge.webView
        else { return }
        webView.load(URLRequest(url: dest))
    }
}
