import XCTest
@testable import VaporMacCore

final class ComposerTextTransformTests: XCTestCase {
    func testOnlyNamedLocalTransformsCanEditAnExistingDraft() {
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(ComposerTextTransform.trim.apply(to: "  one\n two \n"), "one\n two")
        XCTAssertEqual(ComposerTextTransform.quote.apply(to: "one\n\nthree"), "> one\n> \n> three")
        XCTAssertEqual(ComposerTextTransform.bullets.apply(to: "one\n"), "- one\n- ")
        XCTAssertNil(ComposerTextTransform(rawValue: "composer.submit"))
    }
}
