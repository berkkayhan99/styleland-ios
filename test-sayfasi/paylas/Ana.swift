import SwiftUI
// Yalnız deneme: gerçek iOS paylaş menüsünü açan küçük uygulama. Mağaza paketine girmez.
@main struct PaylasDeneme: App {
    var body: some Scene { WindowGroup { VStack(spacing: 40) {
        ShareLink("PAYLAS_BAGLANTI", item: URL(string: "https://example.com/urun?renk=a+b&beden=M")!)
        ShareLink("PAYLAS_YAZI", item: "Keten gömlek https://example.com/urun-2")
    } } }
}
