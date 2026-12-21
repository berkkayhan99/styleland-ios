import UIKit
import Capacitor
import SafariServices

/// Ana görünüm (Main.storyboard): sol kenardan kaydırarak geri / sağdan ileri gitme açık,
/// Safari'deki gibi. Uygulama içi sayfa geçişleri de tarayıcı geçmişine yazıldığından hareket onları izler.
class MainViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        super.capacitorDidLoad()
        webView?.allowsBackForwardNavigationGestures = true
        // ortak sepet: uygulama içi mağaza tarayıcısı (aşağıda StyleShopPlugin)
        bridge?.registerPluginInstance(StyleShopPlugin())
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
