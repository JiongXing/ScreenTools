import XCTest
@testable import ScreenTools

final class UIScaleTests: XCTestCase {
    func testStepsLimitsAndPersistence() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scale = UIScale(defaults: defaults)
        XCTAssertEqual(scale.percent, 150)
        for invalid in [90, 125, 210] {
            scale.setPercent(invalid)
            XCTAssertEqual(scale.percent, 150)
        }
        scale.setPercent(100)
        XCTAssertEqual(scale.minimumContentSize, CGSize(width: 640, height: 440))
        for percent in stride(from: 100, through: 200, by: 10) {
            scale.setPercent(percent)
            XCTAssertEqual(scale.percent, percent)
            XCTAssertEqual(scale.preferredMainSize, CGSize(width: 780 * percent / 100, height: 460 * percent / 100))
            XCTAssertEqual(UIScale(defaults: defaults).percent, percent)
        }
        XCTAssertEqual(scale.minimumContentSize, CGSize(width: 1280, height: 880))
        scale.setPercent(190)
        XCTAssertEqual(scale.percent, 190)
    }
}
