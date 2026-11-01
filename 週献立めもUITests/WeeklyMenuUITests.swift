//
//  WeeklyMenuUITests.swift
//  週献立めも
//
//  UI-001・UI-010（第3段階aは0件の場合だけ）のUIテスト（test-design 第3段階aの共通事項）
//
//  アプリは必ずUIテスト用の起動の引数を付けて起動する。アプリはアプリの一時ディレクトリの中の、起動のたびに新しいUIテスト用のデータベースを使うため、
//  起動のたびにレシピは0件になり、本来の Application Support のデータには触れない。
//  UIテストの実行ファイルからはアプリの保存領域を見られないため、保存先の確認は L-008 (b) で別に行う。
//

import XCTest

final class WeeklyMenuUITests: XCTestCase {

    private static let uiTestArgument = "-WeeklyMenuUITestDatabase"
    private static let emptyGuidance = "レシピがまだありません。右上の「レシピ」からレシピの一覧を開いてください。"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [Self.uiTestArgument]
        app.launch()
        return app
    }

    // UI-001：レシピ0件で起動すると、最小のS-01に案内とレシピのボタンが表示される
    func testUI001_EmptyStateGuidanceOnWeeklyMenu() throws {
        let app = launchApp()

        XCTAssertTrue(app.navigationBars["週間献立"].waitForExistence(timeout: 10), "S-01が表示される")
        XCTAssertTrue(app.staticTexts[Self.emptyGuidance].exists, "0件の案内が表示される")
        XCTAssertTrue(app.navigationBars["週間献立"].buttons["レシピ"].exists, "レシピのボタンが表示される")
    }

    // UI-010（第3段階aの0件の部分）：S-01のレシピのボタンからS-02を開くと0件の案内が表示され、追加ボタンは表示されない。戻る操作でS-01へ戻る
    func testUI010_EmptyRecipeListAndBack() throws {
        let app = launchApp()
        XCTAssertTrue(app.navigationBars["週間献立"].waitForExistence(timeout: 10))

        app.navigationBars["週間献立"].buttons["レシピ"].tap()

        let recipeList = app.navigationBars["レシピ"]
        XCTAssertTrue(recipeList.waitForExistence(timeout: 5), "S-02が表示される")
        XCTAssertTrue(app.staticTexts["レシピがまだありません。"].exists, "0件の案内が表示される")
        XCTAssertFalse(recipeList.buttons["追加"].exists, "第3段階aでは追加ボタンを表示しない")
        XCTAssertEqual(app.cells.count, 0, "レシピの行がない")

        recipeList.buttons["週間献立"].tap()

        XCTAssertTrue(app.navigationBars["週間献立"].waitForExistence(timeout: 5), "戻る操作でS-01へ戻る")
        XCTAssertTrue(app.staticTexts[Self.emptyGuidance].exists)
    }
}
