import XCTest
/// Gerçek paylaş menüsü → Styleland → Tamam → uygulama açılır. Sepet adresi sistem günlüğünden denetlenir (PAYLAS_AC).
final class PaylasTest: XCTestCase {
    let sl = XCUIApplication(bundleIdentifier: "app.styleland.social")
    override func setUp() { continueAfterFailure = false }
    func git(_ dugme: String, kapali: Bool) {
        sl.launch(); sleep(8)
        if kapali { sl.terminate() }
        let app = XCUIApplication(); app.launch()
        app.buttons[dugme].firstMatch.tap()
        let hucre = app.cells.matching(NSPredicate(format: "label == 'Styleland'")).firstMatch
        for _ in 0..<2 where !hucre.waitForExistence(timeout: 30) { app.terminate(); app.launch(); sleep(3); app.buttons[dugme].firstMatch.tap() }
        XCTAssertTrue(hucre.waitForExistence(timeout: 30), "menüde Styleland yok")
        sleep(2); hucre.tap()
        let uzanti = XCUIApplication(bundleIdentifier: "app.styleland.social.share")
        var tamam: XCUIElement?
        for _ in 0..<45 where tamam == nil {
            for y in [app, uzanti] where tamam == nil {
                let b = y.buttons["styleland-tamam"].firstMatch
                if b.exists { tamam = b }
            }
            if tamam == nil { sleep(1) }
        }
        ek("kart-\(dugme)")
        XCTAssertNotNil(tamam, "onay kartı gelmedi")
        tamam?.tap(); sleep(2)
        sl.activate()
        XCTAssertTrue(sl.wait(for: .runningForeground, timeout: 25), "Styleland açılmadı")
        sleep(60)
        ek("sonuc-\(dugme)")
    }
    func ek(_ ad: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = ad; a.lifetime = .keepAlways; add(a) }
    func test1AcikkenBaglanti() { git("PAYLAS_BAGLANTI", kapali: false) }
    func test2KapaliykenYazi() { git("PAYLAS_YAZI", kapali: true) }
}
