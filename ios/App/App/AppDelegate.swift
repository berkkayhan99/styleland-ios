import UIKit
import Capacitor
import SafariServices
import AuthenticationServices
import StoreKit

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
        bridge?.registerPluginInstance(StyleStorePlugin())
    }
}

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
        // Override point for customization after application launch.
        return true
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
