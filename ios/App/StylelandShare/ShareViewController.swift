import UIKit
import UniformTypeIdentifiers

/// iPhone paylaş menüsündeki "Styleland": mağaza uygulamasından ya da Safari'den paylaşılan bağlantıyı alır, Styleland
/// açıldığında sepette ön izlenir (SceneDelegate.openPendingShare). Kendisi sunucuya hiçbir şey göndermez.
/// Android karşılığı: MainActivity.handleShared.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private static let texts: [String: [String]] = [
        "tr": ["Sepete hazır", "Styleland'i açtığında bu ürün sepetinde karşına çıkacak. Onaylamadan hiçbir şey kaydedilmez.", "Tamam", "Bağlantı alınamadı. Ürün bağlantısını kopyalayıp Styleland'de sepete yapıştırabilirsin."],
        "en": ["Ready for your cart", "Open Styleland and this item will be waiting in your cart. Nothing is saved until you confirm.", "Done", "Couldn't read the link. Copy the product link and paste it into your cart in Styleland."],
        "de": ["Bereit für den Warenkorb", "Öffne Styleland, dann erscheint dieser Artikel in deinem Warenkorb. Ohne deine Bestätigung wird nichts gespeichert.", "Fertig", "Der Link konnte nicht gelesen werden. Kopiere den Produktlink und füge ihn in Styleland in den Warenkorb ein."],
        "fr": ["Prêt pour le panier", "Ouvre Styleland et cet article t'attendra dans ton panier. Rien n'est enregistré sans ta confirmation.", "OK", "Impossible de lire le lien. Copie le lien du produit et colle-le dans ton panier Styleland."],
        "es": ["Listo para tu cesta", "Abre Styleland y este artículo aparecerá en tu cesta. No se guarda nada sin tu confirmación.", "Listo", "No se pudo leer el enlace. Copia el enlace del producto y pégalo en tu cesta de Styleland."],
        "ru": ["Готово для корзины", "Откройте Styleland, и этот товар появится в корзине. Без вашего подтверждения ничего не сохраняется.", "Готово", "Не удалось прочитать ссылку. Скопируйте ссылку на товар и вставьте её в корзину Styleland."],
        "ar": ["جاهز للسلة", "افتح Styleland وستجد هذا المنتج في سلتك. لن يُحفظ شيء قبل تأكيدك.", "تم", "تعذّرت قراءة الرابط. انسخ رابط المنتج والصقه في سلتك في Styleland."],
    ]
    private let bordo = UIColor(red: 0x68 / 255, green: 0x13 / 255, blue: 0x2C / 255, alpha: 1)
    private let krem = UIColor(red: 0xF9 / 255, green: 0xF5 / 255, blue: 0xEF / 255, alpha: 1)
    private let heading = UILabel()
    private let message = UILabel()
    private let button = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        let lang = String((Locale.preferredLanguages.first ?? "tr").prefix(2))
        let t = Self.texts[lang] ?? Self.texts["en"]!
        overrideUserInterfaceStyle = .light
        view.backgroundColor = krem
        if lang == "ar" { view.semanticContentAttribute = .forceRightToLeft }

        heading.font = .preferredFont(forTextStyle: .title2)
        heading.textColor = bordo
        message.font = .preferredFont(forTextStyle: .body)
        message.textColor = UIColor(white: 0.17, alpha: 1)
        for l in [heading, message] { l.numberOfLines = 0; l.textAlignment = .center; l.adjustsFontForContentSizeCategory = true }
        var c = UIButton.Configuration.filled()
        c.title = t[2]
        c.baseBackgroundColor = bordo
        c.baseForegroundColor = krem
        c.cornerStyle = .capsule
        c.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 44, bottom: 14, trailing: 44)
        button.configuration = c
        button.accessibilityIdentifier = "styleland-tamam"
        button.addAction(UIAction { [weak self] _ in self?.extensionContext?.completeRequest(returningItems: nil) }, for: .touchUpInside)
        button.isHidden = true

        let stack = UIStackView(arrangedSubviews: [heading, message, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])

        Task { @MainActor in
            let text = await sharedText()
            let ok = !text.isEmpty && text.count <= 4000 && PendingShare.save(text)
            heading.text = ok ? t[0] : "Styleland"
            message.text = ok ? t[1] : t[3]
            button.isHidden = false
            UIAccessibility.post(notification: .screenChanged, argument: heading)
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
}
