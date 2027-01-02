import XCTest
final class PaylasTest: XCTestCase {
    let sl = XCUIApplication(bundleIdentifier: "app.styleland.social")
    func git(_ dugme: String, _ aranan: String, kapali: Bool) {
        if kapali { sl.terminate() } else { sl.launch(); sleep(10) }
        let app = XCUIApplication(); app.launch()
        app.buttons[dugme].firstMatch.tap()
        sleep(4)
        let sb = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let yerler = [app, sb, XCUIApplication(bundleIdentifier: "com.apple.SharingUIService")]
        var hedef: XCUIElement?
        for _ in 0..<10 where hedef == nil {
            for y in yerler where hedef == nil {
                let e = y.descendants(matching: .any).matching(NSPredicate(format: "label == 'Styleland' AND (elementType == %d OR elementType == %d)", XCUIElement.ElementType.cell.rawValue, XCUIElement.ElementType.button.rawValue)).firstMatch
                if e.exists { hedef = e }
            }
            if hedef == nil { sleep(1) }
        }
        ek("menu-\(dugme)")
        guard let h = hedef else { print("PAYLAS_AGAC \(app.debugDescription)"); XCTFail("menüde Styleland yok"); return }
        h.tap()
        XCTAssertTrue(sl.wait(for: .runningForeground, timeout: 25), "Styleland öne gelmedi")
        sleep(22)
        ek("sonuc-\(dugme)")
        let web = sl.webViews.firstMatch
        XCTAssertTrue(web.exists, "sayfa yok")
        let yazilar = web.descendants(matching: .any).allElementsBoundByIndex.prefix(250).map { "\($0.label) \($0.value as? String ?? "")" }.joined(separator: " | ")
        print("PAYLAS_SONUC \(dugme): \(yazilar.prefix(1800))")
        XCTAssertTrue(yazilar.contains(aranan), "paylaşılan bağlantı sepet sayfasında görünmüyor")
    }
    func ek(_ ad: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = ad; a.lifetime = .keepAlways; add(a) }
    func test1AcikkenBaglanti() { git("PAYLAS_BAGLANTI", "example.com", kapali: false) }
    func test2KapaliykenYazi() { git("PAYLAS_YAZI", "example.com", kapali: true) }
}
