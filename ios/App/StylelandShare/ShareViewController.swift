import UIKit
import UniformTypeIdentifiers

/// iPhone paylaş menüsündeki "Styleland": mağaza uygulamasından ya da Safari'den paylaşılan bağlantıyı Styleland
/// sepetinde ön izlemeye açar. Kendisi hiçbir şey kaydetmez ya da göndermez; kullanıcı uygulamada onaylar.
/// Android karşılığı: MainActivity.handleShared. Uygulama tarafı: SceneDelegate.sharedTarget.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private var started = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { @MainActor in
            let text = await sharedText()
            guard !text.isEmpty, text.count <= 4000, let url = Self.appURL(text), openApp(url) else {
                extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
                return
            }
            // uygulama öne gelsin, sonra menü kapansın
            try? await Task.sleep(nanoseconds: 400_000_000)
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// Bağlantı varsa bağlantı, yoksa paylaşılan yazı (mağazalar çoğu kez "ürün adı + bağlantı" yazısı paylaşır)
    private func sharedText() async -> String {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return url.absoluteString }
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let s = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return items.compactMap { $0.attributedContentText?.string }.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func appURL(_ text: String) -> URL? {
        var c = URLComponents()
        c.scheme = "app.styleland.social"
        c.host = "paylas"
        c.queryItems = [URLQueryItem(name: "text", value: text)]
        return c.url
    }

    private func openApp(_ url: URL) -> Bool {
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                app.open(url, options: [:], completionHandler: nil)
                return true
            }
            responder = r.next
        }
        return false
    }
}
