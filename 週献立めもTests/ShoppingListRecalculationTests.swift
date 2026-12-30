//
//  ShoppingListRecalculationTests.swift
//  週献立めも
//
//  第3段階：買い物リストの再計算と状態の単体テスト（本物のデータベース）
//  test-design S-011〜S-015、S-026〜S-029、S-031・S-032、D-009 のデータの部分
//

import XCTest
@testable import WeeklyMenu

@MainActor
final class ShoppingListRecalculationTests: XCTestCase {

    private var environment: AppTestEnvironment?

    override func tearDown() async throws {
        await MainActor.run { environment?.cleanUp() }
        environment = nil
    }

    private static let weekA = "2026-12-21"
    private static let weekB = "2026-12-28"
    private static let weekC = "2027-01-04"

    private let curry = TestData.recipe(1, "カレー", servings: 2, [TestData.numeric(11, "玉ねぎ", "1", "個", order: 0),
                                                               TestData.numeric(12, "牛肉", "200", "g", order: 1)])
    private let salad = TestData.recipe(2, "サラダ", servings: 1, [TestData.numeric(21, "きゅうり", "1", "本", order: 0)])

    // カレーを週A・週B、サラダを週Cで使う（人数はどれも初期値の2人）
    private func makeEnvironment() async throws -> AppTestEnvironment {
        let environment = try await AppTestEnvironment()
        self.environment = environment
        let model = environment.model
        _ = await model.addRecipe(curry)
        _ = await model.addRecipe(salad)
        for (week, recipe) in [(Self.weekA, curry), (Self.weekB, curry), (Self.weekC, salad)] {
            model.selectedWeekKey = week
            _ = await model.addDish(recipe: recipe, weekday: 1)
        }
        return environment
    }

    private func entries(_ model: AppModel, _ week: String) -> [String] {
        (model.data.shoppingList(weekKey: week)?.entries ?? []).map {
            "\($0.item.aggregationName):\(QuantityDisplay.itemText($0.item) ?? "?")" + ($0.purchased ? "[買]" : "") + ($0.manuallyRemoved ? "[削]" : "")
        }
    }

    private func markAll(_ model: AppModel, _ week: String) async {
        for entry in model.data.shoppingList(weekKey: week)?.entries ?? [] {
            _ = await model.setPurchased(true, weekKey: week, itemKey: entry.item.itemKey)
        }
    }

    func testChangeRecalculatesThatWeek() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:1個", "牛肉:200g"])
        XCTAssertEqual(entries(model, Self.weekC), ["きゅうり:2本"])
        XCTAssertEqual(model.data.weeksNeedingRecalculation, [], "変更のあとに再計算して印を0に戻す")
        XCTAssertFalse(model.lastRecalculationFailed)
    }

    // S-011・S-012・S-014：購入済み・手動削除は状態だけを変え、再計算しなければ維持される
    func testStatesPersistWithoutRecalculation() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let items = try XCTUnwrap(model.data.shoppingList(weekKey: Self.weekA)?.entries)
        let purchased = await model.setPurchased(true, weekKey: Self.weekA, itemKey: items[0].item.itemKey)
        XCTAssertEqual(purchased, .committed)
        _ = await model.setManuallyRemoved(true, weekKey: Self.weekA, itemKey: items[1].item.itemKey)
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:1個[買]", "牛肉:200g[削]"])
        XCTAssertEqual(model.data.recipes.count, 2, "レシピは変わらない")
        XCTAssertEqual(model.data.plans.flatMap(\.dishes).count, 3, "献立は変わらない")

        // アプリを起動し直しても維持される（保存先から読み直す）
        try await environment.reload()
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:1個[買]", "牛肉:200g[削]"])
    }

    // S-013：献立の変更で、その週だけが再計算され、状態がリセットされる
    func testDishChangeResetsOnlyThatWeek() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await markAll(model, Self.weekA)
        await markAll(model, Self.weekB)
        let dish = try XCTUnwrap(model.dishes(weekKey: Self.weekA, weekday: 1).first)
        _ = await model.changeServings(dishID: dish.id, input: "4")
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:2個", "牛肉:400g"], "人数を変えた週は再計算され状態がリセットされる")
        XCTAssertEqual(entries(model, Self.weekB), ["玉ねぎ:1個[買]", "牛肉:200g[買]"], "ほかの週は維持される")
    }

    // S-026：レシピの材料の編集で、そのレシピを使う全週が再計算される。使わない週の状態は維持される
    func testIngredientEditRecalculatesAllWeeksUsingRecipe() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        for week in [Self.weekA, Self.weekB, Self.weekC] { await markAll(model, week) }
        let edited = RecipeRecord(id: curry.id, name: curry.name, baselineServings: 2, referenceURL: nil, notes: nil,
                                  ingredients: [TestData.numeric(11, "玉ねぎ", "2", "個", order: 0)])
        let status = await model.updateRecipe(edited)
        XCTAssertEqual(status, .committed)
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:2個"])
        XCTAssertEqual(entries(model, Self.weekB), ["玉ねぎ:2個"])
        XCTAssertEqual(entries(model, Self.weekC), ["きゅうり:2本[買]"])
    }

    // S-027：基準人数の変更でも再計算される
    func testBaselineChangeRecalculates() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let edited = RecipeRecord(id: curry.id, name: curry.name, baselineServings: 4, referenceURL: nil, notes: nil, ingredients: curry.ingredients)
        _ = await model.updateRecipe(edited)
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:0.5個", "牛肉:100g"])
    }

    // S-028：レシピ名・メモだけの変更では再計算せず、状態を維持する
    func testNameOnlyChangeKeepsStates() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await markAll(model, Self.weekA)
        let renamed = RecipeRecord(id: curry.id, name: "ビーフカレー", baselineServings: 2, referenceURL: "https://example.com",
                                   notes: "辛口", ingredients: curry.ingredients)
        _ = await model.updateRecipe(renamed)
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:1個[買]", "牛肉:200g[買]"])
    }

    // S-029：複数週で使うレシピを削除すると、使っていた全週が再計算される（献立のなくなった週は0件のリスト）
    func testRecipeDeletionRecalculates() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        _ = await model.deleteRecipe(id: curry.id)
        XCTAssertEqual(entries(model, Self.weekA), [])
        XCTAssertEqual(entries(model, Self.weekB), [])
        XCTAssertNotNil(model.data.shoppingList(weekKey: Self.weekA), "週のリストは0件で残る")
        XCTAssertEqual(entries(model, Self.weekC), ["きゅうり:2本"])
    }

    // S-015・S-031・S-032・D-009：計算が失敗したら、全対象週で旧リストと状態を保持し、印を残す。再起動後も再試行できる
    func testCalculationFailureKeepsOldListsInAllWeeks() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await markAll(model, Self.weekA)
        await markAll(model, Self.weekB)
        // 保存値を不正にする（通常の保存では起こらない）。そのうえで材料を変更して再計算させる
        try environment.execute("UPDATE recipe_ingredient SET numeric_amount = '7.50' WHERE id = '\(TestData.id(12))'")
        try await environment.reload()
        let edited = RecipeRecord(id: curry.id, name: curry.name, baselineServings: 2, referenceURL: nil, notes: nil,
                                  ingredients: [curry.ingredients[0], TestData.numeric(12, "牛肉", "7.50", "g", order: 1),
                                                TestData.numeric(13, "にんじん", "1", "本", order: 2)])
        let status = await model.updateRecipe(edited)
        XCTAssertEqual(status, .committed, "レシピの変更そのものは確定する")
        XCTAssertTrue(model.lastRecalculationFailed)
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:1個[買]", "牛肉:200g[買]"], "旧リストと状態を保持する")
        XCTAssertEqual(entries(model, Self.weekB), ["玉ねぎ:1個[買]", "牛肉:200g[買]"], "一部の週だけが更新されない")
        XCTAssertEqual(model.data.weeksNeedingRecalculation, [Self.weekA, Self.weekB])

        // 再起動後も印が残り、正しい値に直せば再試行で反映される
        try await environment.reload()
        XCTAssertEqual(model.data.weeksNeedingRecalculation, [Self.weekA, Self.weekB])
        let fixed = RecipeRecord(id: curry.id, name: curry.name, baselineServings: 2, referenceURL: nil, notes: nil,
                                 ingredients: [curry.ingredients[0], TestData.numeric(12, "牛肉", "7.5", "g", order: 1)])
        _ = await model.updateRecipe(fixed)
        XCTAssertFalse(model.lastRecalculationFailed)
        XCTAssertEqual(entries(model, Self.weekA), ["玉ねぎ:1個", "牛肉:7.5g"])
        XCTAssertEqual(model.data.weeksNeedingRecalculation, [])
    }

    // 再試行の操作：印の立っている週を再計算する（印がなければ何もしない）
    func testRetryRecalculation() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        try environment.execute("UPDATE shopping_list_week SET needs_recalculation = 1 WHERE week_key = '\(Self.weekC)'")
        try await environment.reload()
        XCTAssertEqual(model.data.weeksNeedingRecalculation, [Self.weekC])
        await model.recalculatePendingWeeks()
        XCTAssertEqual(model.data.weeksNeedingRecalculation, [])
        XCTAssertEqual(entries(model, Self.weekC), ["きゅうり:2本"])
    }
}
