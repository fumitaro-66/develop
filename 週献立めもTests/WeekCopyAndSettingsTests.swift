//
//  WeekCopyAndSettingsTests.swift
//  週献立めも
//
//  第4段階：週コピーと調味料辞書の単体テスト（本物のデータベース）
//  test-design P-005〜P-007、C-001・C-002、S-030 のデータの部分と、コピー・設定の保存の失敗（トリガーで起こす）
//

import XCTest
@testable import WeeklyMenu

@MainActor
final class WeekCopyAndSettingsTests: XCTestCase {

    private var environment: AppTestEnvironment?

    override func tearDown() async throws {
        await MainActor.run { environment?.cleanUp() }
        environment = nil
    }

    private static let source = "2026-12-21"
    private static let destination = "2026-12-28"
    private static let other = "2027-01-04"

    private let curry = TestData.recipe(1, "カレー", servings: 2, [TestData.numeric(11, "玉ねぎ", "1", "個", order: 0),
                                                               TestData.numeric(12, "醤油", "1", "大さじ", order: 1)])
    private let salad = TestData.recipe(2, "サラダ", servings: 1, [TestData.numeric(21, "きゅうり", "1", "本", order: 0)])

    private func makeEnvironment() async throws -> AppTestEnvironment {
        let environment = try await AppTestEnvironment()
        self.environment = environment
        _ = await environment.model.addRecipe(curry)
        _ = await environment.model.addRecipe(salad)
        return environment
    }

    private func add(_ model: AppModel, week: String, _ dishes: [(RecipeRecord, Int)]) async {
        model.selectedWeekKey = week
        for (recipe, weekday) in dishes { _ = await model.addDish(recipe: recipe, weekday: weekday) }
    }

    private func summary(_ model: AppModel, _ week: String) -> [String] {
        (model.data.plan(weekKey: week)?.dishes ?? []).map { "\($0.weekday):\($0.recipeID.suffix(1)):\($0.servings):\($0.displayOrder)" }
    }

    // MARK: - 週コピー

    // P-005：コピー先が空の週へコピーする。曜日・料理・人数・順序が複製され、独立した献立になる
    func testCopyToEmptyWeek() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await add(model, week: Self.source, [(curry, 1), (salad, 1), (curry, 5)])
        let dish = try XCTUnwrap(model.dishes(weekKey: Self.source, weekday: 1).first)
        _ = await model.changeServings(dishID: dish.id, input: "3")
        let sourceBefore = try XCTUnwrap(model.data.plan(weekKey: Self.source))

        model.selectedWeekKey = Self.destination
        XCTAssertEqual(model.copyAvailability(from: Self.source), .ready(replacesExisting: false))
        let status = await model.copyWeek(from: Self.source)
        XCTAssertEqual(status, .committed)
        XCTAssertEqual(summary(model, Self.destination), summary(model, Self.source))
        XCTAssertEqual(model.data.plan(weekKey: Self.source), sourceBefore, "コピー元は変わらない")
        let copiedIDs = Set(model.data.plan(weekKey: Self.destination)!.dishes.map(\.id))
        XCTAssertTrue(copiedIDs.isDisjoint(with: sourceBefore.dishes.map(\.id)), "独立した献立登録を作る")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.destination)?.entries.map(\.item.aggregationName), ["玉ねぎ", "醤油", "きゅうり"])
    }

    // P-007：コピー先に献立がある場合は置き換え（確認は画面で行う）。コピー先の状態はリセットされ、ほかの週は変わらない
    func testCopyReplacesDestinationAndResetsStates() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await add(model, week: Self.source, [(curry, 2)])
        await add(model, week: Self.destination, [(salad, 1), (salad, 3)])
        await add(model, week: Self.other, [(salad, 1)])
        for week in [Self.destination, Self.other] {
            for entry in model.data.shoppingList(weekKey: week)?.entries ?? [] {
                _ = await model.setPurchased(true, weekKey: week, itemKey: entry.item.itemKey)
            }
        }
        model.selectedWeekKey = Self.destination
        XCTAssertEqual(model.copyAvailability(from: Self.source), .ready(replacesExisting: true), "置き換えの確認が必要")

        _ = await model.copyWeek(from: Self.source)
        XCTAssertEqual(summary(model, Self.destination), ["2:1:2:0"], "週全体を置き換える")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.destination)?.entries.map(\.purchased), [false, false], "状態はリセット")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.other)?.entries.map(\.purchased), [true], "ほかの週は維持")
    }

    // コピーを実行できない場合（コピー元が空、同じ週）
    func testCopyUnavailable() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await add(model, week: Self.destination, [(salad, 1)])
        model.selectedWeekKey = Self.destination
        XCTAssertEqual(model.copyAvailability(from: Self.source), .sourceEmpty)
        XCTAssertEqual(model.copyAvailability(from: Self.destination), .sameWeek)
        let status = await model.copyWeek(from: Self.source)
        XCTAssertEqual(status, .notCommitted, "空のコピー元では実行しない")
        XCTAssertEqual(summary(model, Self.destination), ["1:2:2:0"])
    }

    // P-006 と、コピーの保存の失敗：コピー先を変えない（途中までの置き換えを残さない）
    func testCopyFailureKeepsDestination() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await add(model, week: Self.source, [(curry, 1), (salad, 2)])
        await add(model, week: Self.destination, [(salad, 4)])
        let before = model.data
        // コピー先の2件目の料理の挿入を失敗させる（テスト用のデータベースだけに作るトリガー）
        try environment.execute("""
            CREATE TRIGGER test_fail_copy BEFORE INSERT ON planned_dish WHEN NEW.weekday = 2
              AND NEW.plan_id = (SELECT id FROM weekly_plan WHERE week_key = '\(Self.destination)')
            BEGIN SELECT RAISE(ABORT, 'test'); END
            """)
        model.selectedWeekKey = Self.destination
        let status = await model.copyWeek(from: Self.source)
        XCTAssertEqual(status, .notCommitted)
        XCTAssertEqual(model.data, before, "コピー先・コピー元・買い物リストとも変わらない")
    }

    // MARK: - 調味料辞書

    // C-001：空欄・重複は追加しない
    func testSeasoningValidation() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let first = await model.addSeasoning("　塩 ")
        XCTAssertEqual(first, .saved(.committed))
        XCTAssertEqual(model.data.seasonings.map(\.name), ["塩"], "前後の空白を除去して保存する")
        for (input, error) in [("", SeasoningInputError.empty), ("　 ", .empty), ("塩", .duplicate), (" 塩", .duplicate)] {
            let result = await model.addSeasoning(input)
            XCTAssertEqual(result, .invalid(error), input)
        }
        let different = await model.addSeasoning("しお")
        XCTAssertEqual(different, .saved(.committed), "表記の違う名前は別の名前")
        XCTAssertEqual(model.data.seasonings.map(\.sourceType), ["user", "user"])
    }

    // C-002・S-030：調味料の追加・削除で、その名前と完全一致する材料を含む週だけが再計算される
    func testSeasoningChangeRecalculatesOnlyMatchingWeeks() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        await add(model, week: Self.source, [(curry, 1)])
        await add(model, week: Self.other, [(salad, 1)])
        for week in [Self.source, Self.other] {
            for entry in model.data.shoppingList(weekKey: week)?.entries ?? [] {
                _ = await model.setPurchased(true, weekKey: week, itemKey: entry.item.itemKey)
            }
        }
        _ = await model.addSeasoning("醤油")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.source)?.entries.map { "\($0.item.aggregationName)\($0.purchased)" },
                       ["玉ねぎfalse"], "醤油が除外され、その週は状態がリセットされる")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.other)?.entries.map(\.purchased), [true], "ほかの週は維持")

        let soy = try XCTUnwrap(model.data.seasonings.first { $0.name == "醤油" })
        _ = await model.deleteSeasoning(id: soy.id)
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.source)?.entries.map(\.item.aggregationName), ["玉ねぎ", "醤油"], "削除すると再表示")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.other)?.entries.map(\.purchased), [true])
    }

    // 設定の保存の失敗：旧設定を維持する
    func testSeasoningSaveFailureKeepsOldSettings() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        _ = await model.addSeasoning("塩")
        try environment.execute("CREATE TRIGGER test_fail_seasoning BEFORE INSERT ON seasoning WHEN NEW.seasoning_name = '禁止' BEGIN SELECT RAISE(ABORT, 'test'); END")
        let result = await model.addSeasoning("禁止")
        XCTAssertEqual(result, .saved(.notCommitted))
        XCTAssertEqual(model.data.seasonings.map(\.name), ["塩"])
        let missing = await model.deleteSeasoning(id: TestData.id(99))
        XCTAssertEqual(missing, .notCommitted)
        XCTAssertEqual(model.data.seasonings.map(\.name), ["塩"])
    }
}
