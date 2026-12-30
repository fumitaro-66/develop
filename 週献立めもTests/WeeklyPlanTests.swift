//
//  WeeklyPlanTests.swift
//  週献立めも
//
//  第2段階：週の扱い（technical-design 5章）と、週間献立の操作の単体テスト
//  P-001〜P-004 のデータの部分を確かめる（画面の操作の確認は、テスト工程で P の各行として行う）。
//

import XCTest
@testable import WeeklyMenu

@MainActor
final class WeeklyPlanTests: XCTestCase {

    private var environment: AppTestEnvironment?

    override func tearDown() async throws {
        await MainActor.run { environment?.cleanUp() }
        environment = nil
    }

    private func makeEnvironment() async throws -> AppTestEnvironment {
        let environment = try await AppTestEnvironment()
        self.environment = environment
        return environment
    }

    private func date(_ string: String, _ timeZone: TimeZone) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        return formatter.date(from: string)!
    }

    // MARK: - 週の扱い

    func testWeekKeyIsLocalMonday() {
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let calendar = WeekCalendar.localCalendar(timeZone: tokyo)
        // 2026-12-28 は月曜日
        XCTAssertEqual(WeekCalendar.weekKey(containing: date("2026-12-28T00:00:00+09:00", tokyo), calendar: calendar), "2026-12-28")
        XCTAssertEqual(WeekCalendar.weekKey(containing: date("2027-01-03T23:59:59+09:00", tokyo), calendar: calendar), "2026-12-28",
                       "日曜日の終わりまで同じ週（年をまたぐ）")
        XCTAssertEqual(WeekCalendar.weekKey(containing: date("2027-01-04T00:00:00+09:00", tokyo), calendar: calendar), "2027-01-04")
        // 同じ時刻でも、ローカルの日付で週を決める（UTCでは日曜日だが、東京では月曜日）
        XCTAssertEqual(WeekCalendar.weekKey(containing: date("2027-01-03T16:00:00Z", tokyo), calendar: calendar), "2027-01-04")
    }

    func testWeekKeyAcrossDaylightSavingTime() {
        let newYork = TimeZone(identifier: "America/New_York")!
        let calendar = WeekCalendar.localCalendar(timeZone: newYork)
        // 2026-03-08 に夏時間が始まる（日曜日）
        XCTAssertEqual(WeekCalendar.weekKey(containing: date("2026-03-08T23:30:00-04:00", newYork), calendar: calendar), "2026-03-02")
        XCTAssertEqual(WeekCalendar.weekKey("2026-03-02", offsetByWeeks: 1, calendar: calendar), "2026-03-09")
        XCTAssertEqual(WeekCalendar.weekKey("2026-11-02", offsetByWeeks: -1, calendar: calendar), "2026-10-26", "夏時間の終わりをまたぐ")
    }

    func testWeekKeyValidation() {
        XCTAssertTrue(WeekCalendar.isValidWeekKey("2026-12-28"))
        XCTAssertFalse(WeekCalendar.isValidWeekKey("2026-12-29"), "月曜日でない")
        XCTAssertFalse(WeekCalendar.isValidWeekKey("2026-02-30"), "実在しない日付")
        XCTAssertFalse(WeekCalendar.isValidWeekKey("2026-1-05"))
        XCTAssertFalse(WeekCalendar.isValidWeekKey("２０２６-12-28"))
        XCTAssertEqual(WeekCalendar.weekKey("2026-12-28", offsetByWeeks: 1), "2027-01-04")
        XCTAssertEqual(WeekCalendar.weekKey("2026-12-28", offsetByWeeks: -52), "2025-12-29")
        XCTAssertNil(WeekCalendar.weekKey("2026-12-29", offsetByWeeks: 1))
    }

    func testLabels() {
        XCTAssertEqual(WeekCalendar.dayLabel(weekKey: "2026-12-28", weekday: 7), "1月3日（日）")
        XCTAssertEqual(WeekCalendar.weekLabel(weekKey: "2026-12-28"), "2026年12月28日（月）〜1月3日（日）")
    }

    // MARK: - 献立の操作

    func testAddDishesKeepsOrderAndMarksWeek() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let curry = TestData.recipe(1, "カレー", servings: 4)
        let salad = TestData.recipe(2, "サラダ")
        _ = await model.addRecipe(curry)
        _ = await model.addRecipe(salad)
        model.selectedWeekKey = "2026-12-28"

        let first = await model.addDish(recipe: curry, weekday: 1)
        XCTAssertEqual(first, .committed)
        _ = await model.addDish(recipe: salad, weekday: 1)
        _ = await model.addDish(recipe: curry, weekday: 1)   // 同じ料理を複数回追加できる
        _ = await model.addDish(recipe: salad, weekday: 7)

        let monday = model.dishes(weekKey: "2026-12-28", weekday: 1)
        XCTAssertEqual(monday.map(\.recipeID), [curry.id, salad.id, curry.id], "追加の順に並ぶ")
        XCTAssertEqual(monday.map(\.displayOrder), [0, 1, 2])
        XCTAssertEqual(monday.map(\.servings), [2, 2, 2], "人数の初期値は2人（基準人数4人のレシピも2人。2026-12-31 ユーザー決定）")
        XCTAssertEqual(model.dishes(weekKey: "2026-12-28", weekday: 7).count, 1)
        XCTAssertEqual(model.data.plans.count, 1, "週の献立は1件")
        // 再計算の印は元の変更と同じトランザクションで保存され、そのあとの再計算の反映で0に戻る（第3段階）
        XCTAssertEqual(try environment.query("SELECT week_key, needs_recalculation FROM shopping_list_week"), [["2026-12-28", "0"]])
    }

    func testRemoveDishKeepsRecipeAndPlan() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let curry = TestData.recipe(1, "カレー")
        _ = await model.addRecipe(curry)
        model.selectedWeekKey = "2026-12-28"
        _ = await model.addDish(recipe: curry, weekday: 3)
        let dish = try XCTUnwrap(model.dishes(weekKey: "2026-12-28", weekday: 3).first)

        let status = await model.removeDish(id: dish.id)
        XCTAssertEqual(status, .committed)
        XCTAssertEqual(model.dishes(weekKey: "2026-12-28", weekday: 3), [])
        XCTAssertEqual(model.recipes, [curry], "献立から削除してもレシピは削除しない")
        XCTAssertEqual(model.data.plans.map(\.weekKey), ["2026-12-28"], "週の献立は残す")
        let again = await model.removeDish(id: dish.id)
        XCTAssertEqual(again, .notCommitted, "ない料理の削除は取り消す")
    }

    func testChangeServingsValidatesInput() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let curry = TestData.recipe(1, "カレー")
        _ = await model.addRecipe(curry)
        _ = await model.addDish(recipe: curry, weekday: 2)
        let dish = try XCTUnwrap(model.dishes(weekKey: model.selectedWeekKey, weekday: 2).first)

        for invalid in ["0", "100", "1.5", "-1", "", "a", "00"] {
            let result = await model.changeServings(dishID: dish.id, input: invalid)
            XCTAssertEqual(result, .invalidInput, invalid)
        }
        let result = await model.changeServings(dishID: dish.id, input: "０５")
        XCTAssertEqual(result, .saved(.committed))
        XCTAssertEqual(model.dishes(weekKey: model.selectedWeekKey, weekday: 2).first?.servings, 5)
    }

    func testWeekNavigation() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        XCTAssertEqual(model.selectedWeekKey, WeekCalendar.weekKey(containing: Date()), "起動時は現在の週")
        model.selectedWeekKey = "2026-12-28"
        model.showWeek(offsetBy: 1)
        XCTAssertEqual(model.selectedWeekKey, "2027-01-04")
        model.showWeek(offsetBy: -2)
        XCTAssertEqual(model.selectedWeekKey, "2026-12-21")
    }

    // R-012：レシピの削除で、全週の関連する料理が削除され、週の献立は残る
    func testDeletingRecipeRemovesDishesInAllWeeks() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let curry = TestData.recipe(1, "カレー")
        let salad = TestData.recipe(2, "サラダ")
        _ = await model.addRecipe(curry)
        _ = await model.addRecipe(salad)
        for week in ["2026-12-21", "2026-12-28"] {
            model.selectedWeekKey = week
            _ = await model.addDish(recipe: curry, weekday: 1)
            _ = await model.addDish(recipe: salad, weekday: 1)
        }
        let status = await model.deleteRecipe(id: curry.id)
        XCTAssertEqual(status, .committed)
        XCTAssertEqual(model.data.plans.flatMap(\.dishes).map(\.recipeID), [salad.id, salad.id])
        XCTAssertEqual(model.data.plans.map(\.weekKey), ["2026-12-21", "2026-12-28"])
    }
}
