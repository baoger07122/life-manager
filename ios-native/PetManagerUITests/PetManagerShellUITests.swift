import XCTest

final class PetManagerShellUITests: XCTestCase {
    func testPetManagerStartsOnPetTabWithOnlyTwoTabs() {
        let app = XCUIApplication()
        app.launchArguments.append("-codex-reset-pet-manager-data")
        app.launch()

        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.waitForExistence(timeout: 10))
        XCTAssertEqual(tabBar.buttons.count, 2)
        XCTAssertTrue(tabBar.buttons["宠物"].exists)
        XCTAssertTrue(tabBar.buttons["设置"].exists)
        XCTAssertTrue(app.staticTexts["宠物"].exists)

        tabBar.buttons["设置"].tap()
        XCTAssertTrue(app.buttons["pet-manager-import-button"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["宠物档案"].exists)
        XCTAssertTrue(app.buttons["事项类型"].exists)
        XCTAssertTrue(app.buttons["猫咪偏好"].exists)
        XCTAssertTrue(app.buttons["宠物分类"].exists)
        XCTAssertTrue(app.buttons["宠物品牌"].exists)
        XCTAssertTrue(app.buttons["包装形式"].exists)

        app.buttons["宠物分类"].tap()
        XCTAssertTrue(app.navigationBars["分类管理"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["模块"].exists)
    }

    func testSettingsDoesNotExposeHomeOrFoodFeatures() {
        let app = XCUIApplication()
        app.launchArguments.append("-codex-reset-pet-manager-data")
        app.launch()
        let settingsTab = app.tabBars.buttons["设置"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))
        settingsTab.tap()

        XCTAssertFalse(app.staticTexts["食品、分类与品牌"].exists)
        XCTAssertFalse(app.staticTexts["数据概览"].exists)
        XCTAssertFalse(app.staticTexts["Web 功能基线"].exists)
        XCTAssertFalse(app.staticTexts["UI 组件库"].exists)
        XCTAssertFalse(app.staticTexts["存放位置管理"].exists)
        let version = app.staticTexts["pet-manager-app-version"]
        for _ in 0..<6 where !version.exists {
            app.swipeUp()
        }
        XCTAssertTrue(version.waitForExistence(timeout: 5))
    }
}
