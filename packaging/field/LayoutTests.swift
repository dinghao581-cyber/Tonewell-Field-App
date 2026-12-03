import UIKit
import XCTest

final class FieldLayoutTests: XCTestCase {
    @MainActor
    func testRotateIPadToLandscape() {
        let device = XCUIDevice.shared
        for orientation: UIDeviceOrientation in [.landscapeRight, .landscapeLeft] {
            device.orientation = orientation
            XCTAssertEqual(device.orientation, orientation)
        }
    }
}

extension FieldLayoutTests {
    @MainActor
    func testIndependentExportAndOneTimeScreen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--field-use-layout-fixture", "--field-test-unlock-without-owner",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let export = app.buttons["field-export"]
        XCTAssertTrue(export.waitForExistence(timeout: 15))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: export)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        export.tap()
        let independent = app.buttons["field-independent-export"]
        XCTAssertTrue(independent.waitForExistence(timeout: 5))
        independent.tap()
        let password = app.secureTextFields["field-export-passphrase"]
        let repeated = app.secureTextFields["field-export-repeat"]
        XCTAssertTrue(password.waitForExistence(timeout: 5))
        password.tap()
        password.typeText("Test phrase 2026")
        repeated.tap()
        repeated.typeText("Test phrase 2026\n")
        let encrypt = app.buttons["field-encrypt"]
        XCTAssertTrue(encrypt.isEnabled)
        encrypt.tap()
        let keyScreen = app.staticTexts["field-key-screen"]
        XCTAssertTrue(keyScreen.waitForExistence(timeout: 15))
        let done = app.buttons["field-key-done"]
        XCTAssertFalse(done.isEnabled)
        let written = app.descendants(matching: .any)["field-words-written"].firstMatch
        XCTAssertTrue(written.exists)
        written.tap()
        XCTAssertTrue(done.isEnabled)
        XCUIDevice.shared.press(.home)
        app.activate()
        // After leaving the app the words stay hidden until the owner unlocks again (no passcode here: shown on tap).
        let unlock = app.buttons["field-unlock-words"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 10))
        XCTAssertFalse(keyScreen.exists && keyScreen.isHittable)
        unlock.tap()
        XCTAssertTrue(keyScreen.waitForExistence(timeout: 10))
        XCTAssertTrue(done.isEnabled)
        done.tap()
        XCTAssertTrue(keyScreen.waitForNonExistence(timeout: 5))
        let library = app.buttons["field-encrypted-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 5))
        library.tap()
        let rows = app.buttons.matching(identifier: "field-encrypted-row-2")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        // Delete: swipe, confirm, and the file is gone from the list.
        let before = rows.count
        rows.firstMatch.swipeLeft()
        let swipeDelete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5))
        swipeDelete.tap()
        let confirm = app.sheets.buttons["Delete"].exists ? app.sheets.buttons["Delete"]
            : app.buttons.matching(NSPredicate(format: "label == 'Delete'")).element(boundBy: 0)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        let fewer = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == %d", before - 1), object: rows)
        XCTAssertEqual(XCTWaiter.wait(for: [fewer], timeout: 10), .completed)
    }
}

extension FieldLayoutTests {
    @MainActor
    func testKeyScreenHidesWithActiveCaptureTrait() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let probe = ["--field-key-screen-probe", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments = probe
        app.launch()
        let title = app.staticTexts["field-key-screen"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertTrue(isBlackAppArea(XCUIScreen.main.screenshot().image))
        app.terminate()

        app.launchArguments = probe + ["--field-test-capture-state"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        let blank = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.isBlackAppArea(XCUIScreen.main.screenshot().image)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [blank], timeout: 10), .completed)
        XCTAssertFalse(title.exists)
    }

    private func isBlackAppArea(_ image: UIImage) -> Bool {
        guard let image = image.cgImage, image.width > 200, image.height > 400,
              let crop = image.cropping(to: CGRect(x: image.width / 8, y: image.height / 8,
                                                  width: image.width * 3 / 4, height: image.height * 2 / 3))
        else { return false }
        let width = crop.width
        let height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn && stride(from: 0, to: pixels.count, by: 4).allSatisfy {
            pixels[$0] <= 1 && pixels[$0 + 1] <= 1 && pixels[$0 + 2] <= 1
        }
    }

    @MainActor
    func testEncryptedLibraryOpensAfterChecksumAndClosesOnBackground() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--field-no-intro", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let library = app.buttons["field-encrypted-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 5))
        library.tap()
        let row = app.buttons.matching(identifier: "field-encrypted-row-2").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()

        let scroll = app.scrollViews.firstMatch
        let words = ("abandon amount liar amount expire adjust cage candy arch gather drum bullet " +
                     "absurd math era live bid rhythm alien crouch range attend journey unaware").split(separator: " ")
        for (index, word) in words.enumerated() {
            let field = app.secureTextFields["field-open-word-\(index + 1)"]
            makeHittable(field, in: scroll)
            field.tap()
            if index == 0 {
                field.typeText("aba")
                let suggestion = app.buttons["abandon"]
                XCTAssertTrue(suggestion.waitForExistence(timeout: 5))
                suggestion.tap()
            } else {
                field.typeText(index == 23 ? "abandon\n" : String(word) + "\n")
            }
        }
        let passphrase = app.secureTextFields["field-open-passphrase"]
        makeHittable(passphrase, in: scroll)
        passphrase.tap()
        passphrase.typeText("Field test 2026\n")
        let open = app.buttons["field-open-encrypted"]
        makeHittable(open, in: scroll)
        open.tap()
        let message = app.staticTexts["field-open-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertTrue(message.label.contains("words, passphrase or file") || message.label.contains("密钥词、口令或文件"))
        let preview = app.descendants(matching: .any)["field-decrypted-image"].firstMatch
        XCTAssertFalse(preview.exists)

        let last = app.secureTextFields["field-open-word-24"]
        makeHittable(last, in: scroll)
        last.tap()
        last.typeText("unaware\n") // A fresh edit in a secure UITextField replaces its existing text.
        makeHittable(open, in: scroll)
        open.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        let photos = app.buttons["field-viewer-photos"]
        photos.tap()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        app.sheets.firstMatch.buttons.allElementsBoundByIndex.last?.tap()
        XCTAssertTrue(preview.exists)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func makeHittable(_ element: XCUIElement, in scroll: XCUIElement) {
        for _ in 0..<7 where !element.isHittable {
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
            start.press(forDuration: 0.02, thenDragTo: end)
        }
        XCTAssertTrue(element.isHittable)
    }
}

extension FieldLayoutTests {
    @MainActor
    func testIPadNativeKeyScreenshot() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--field-key-screen-probe", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.staticTexts["field-key-screen"].waitForExistence(timeout: 10))
        app.typeKey("3", modifierFlags: [.command, .shift])
    }
}
