//
//  ShoppingListCalculationTests.swift
//  週献立めも
//
//  第3段階：買い物リストの計算・集約・表示の単体テスト（データベースを使わない）
//  test-design S-001〜S-010、S-016〜S-025、S-033〜S-039
//

import XCTest
@testable import WeeklyMenu

final class ShoppingListCalculationTests: XCTestCase {

    private static let week = "2026-12-28"

    // 1つのレシピを、曜日ごとに指定の人数で使う献立のデータを作る
    private func data(_ recipes: [RecipeRecord], dishes: [(recipe: Int, servings: Int, weekday: Int)], seasonings: [String] = []) -> AppData {
        let planned = dishes.enumerated().map { offset, dish in
            PlannedDishRecord(id: TestData.id(900 + offset), recipeID: recipes[dish.recipe].id, weekday: dish.weekday,
                              servings: dish.servings, displayOrder: offset)
        }
        return AppData(recipes: recipes, plans: [WeeklyPlanRecord(id: TestData.id(800), weekKey: Self.week, dishes: planned)],
                       seasonings: seasonings.enumerated().map { SeasoningRecord(id: TestData.id(700 + $0.offset), name: $0.element, sourceType: "user") })
    }

    private func numericRecipe(_ n: Int, servings: Int = 2, _ items: [(String, String, String)]) -> RecipeRecord {
        TestData.recipe(n, "R\(n)", servings: servings,
                        items.enumerated().map { TestData.numeric(n * 100 + $0.offset, $0.element.0, $0.element.1, $0.element.2, order: $0.offset) })
    }

    private func calculate(_ data: AppData) throws -> [String] {
        try ShoppingListCalculator.calculate(weekKey: Self.week, data: data).map { item in
            "\(item.aggregationName):" + (QuantityDisplay.itemText(item) ?? "?")
        }
    }

    private func quantities(_ data: AppData) throws -> [String?] {
        try ShoppingListCalculator.calculate(weekKey: Self.week, data: data).map(\.numericQuantity)
    }

    // S-001・S-002：人数の倍率と、同じ材料・同じ単位の合算
    func testScalingAndSumming() throws {
        let a = numericRecipe(1, [("玉ねぎ", "1", "個"), ("豚肉", "200", "g")])
        let b = numericRecipe(2, [("玉ねぎ", "0.5", "個")])
        XCTAssertEqual(try calculate(data([a, b], dishes: [(0, 4, 1), (1, 2, 2)])), ["玉ねぎ:2.5個", "豚肉:400g"])
    }

    // S-003・S-004：表記ゆれ対応表での集約と、対応表にない名前の完全一致
    func testNameMapping() throws {
        let a = numericRecipe(1, [("玉ねぎ", "1", "個"), ("玉葱", "1", "個"), ("新玉ねぎ", "1", "個"), ("新玉ねぎ", "2", "個")])
        XCTAssertEqual(try calculate(data([a], dishes: [(0, 2, 1)])), ["玉ねぎ:2個", "新玉ねぎ:3個"])
    }

    // S-005・S-006・S-018〜S-020・S-038：既知単位の換算
    func testKnownUnitConversion() throws {
        let a = numericRecipe(1, [("小麦粉", "1", "kg"), ("小麦粉", "500", "ｇ"), ("小麦粉", "200", "g"),
                                  ("牛乳", "1", "L"), ("牛乳", "0.5", "l"), ("牛乳", "100", "mL"), ("牛乳", "50", "ｍｌ"), ("牛乳", "1", "Ｌ"),
                                  ("水", "100", "cc"), ("水", "200", "ml"), ("水", "50", "ｃｃ"),
                                  ("砂糖粉", "0.0015", "kg"), ("砂糖粉", "0.5", "g")])
        XCTAssertEqual(try calculate(data([a], dishes: [(0, 2, 1)])), ["小麦粉:1700g", "牛乳:2650ml", "水:350ml", "砂糖粉:2g"])
        XCTAssertEqual(try quantities(data([a], dishes: [(0, 2, 1)]))[3], "2", "誤差なく2")
    }

    // S-007・S-021・S-022：換算できない単位は別数量。定義済み表記以外は換算しない
    func testIncompatibleUnitsStaySeparate() throws {
        let a = numericRecipe(1, [("玉ねぎ", "2", "個"), ("玉ねぎ", "200", "g"), ("玉ねぎ", "100", "グラム"), ("玉ねぎ", "1", "KG"),
                                  ("玉ねぎ", "1", "Kg"), ("牛乳", "100", "ML"), ("牛乳", "100", "CC"),
                                  ("砂糖x", "1", "大さじ"), ("砂糖x", "1", "小さじ"), ("砂糖x", "2", "大さじ"), ("玉ねぎ", "1", "個")])
        XCTAssertEqual(try calculate(data([a], dishes: [(0, 2, 1)])),
                       ["玉ねぎ:3個", "玉ねぎ:200g", "玉ねぎ:100グラム", "玉ねぎ:1KG", "玉ねぎ:1Kg", "牛乳:100ML", "牛乳:100CC",
                        "砂糖x:3大さじ", "砂糖x:1小さじ"])
    }

    // S-008・S-023：文字数量は合算も倍率計算もしない。同じ文字数量は1つにまとめる
    func testTextQuantities() throws {
        let a = TestData.recipe(1, "R1", [TestData.text(1, "黒こしょう", "少々", order: 0), TestData.text(2, "黒こしょう", "適量", order: 1)])
        let b = TestData.recipe(2, "R2", [TestData.text(3, "黒こしょう", "少々", order: 0)])
        XCTAssertEqual(try calculate(data([a, b], dishes: [(0, 4, 1), (1, 2, 1)])), ["黒こしょう:少々", "黒こしょう:適量"])
    }

    // S-009・S-010・S-016・S-017：調味料は元の材料名の完全一致で除外する
    func testSeasoningExclusionUsesOriginalName() throws {
        let a = numericRecipe(1, [("しょうゆ", "1", "大さじ"), ("醤油", "1", "大さじ"), ("ミリン", "1", "大さじ"), ("ﾐﾘﾝ", "1", "大さじ"),
                                  ("みりん", "1", "大さじ"), ("塩", "1", "g")])
        let all = data([a], dishes: [(0, 2, 1)], seasonings: ["しょうゆ", "みりん", "塩"])
        XCTAssertEqual(try calculate(all), ["醤油:1大さじ", "ミリン:1大さじ", "ﾐﾘﾝ:1大さじ"])
        // 対応表で集約名が「しょうゆ」になっても、元の名前が辞書にないので除外しない（テスト用の対応表）
        let items = try ShoppingListCalculator.calculate(weekKey: Self.week, data: all,
                                                         aggregationName: { $0 == "醤油" ? "しょうゆ" : $0 })
        XCTAssertEqual(items.map(\.aggregationName), ["しょうゆ", "ミリン", "ﾐﾘﾝ"])
    }

    // S-024・S-025：Decimalの精度と表示
    func testDecimalPrecision() throws {
        let a = numericRecipe(1, servings: 3, [("材料", "1", "個")])
        let three = data([a], dishes: [(0, 1, 1), (0, 1, 2), (0, 1, 3)])
        XCTAssertEqual(try quantities(three), ["0.99999999999999999999999999999999999999"], "内部値はDecimalの38桁")
        XCTAssertEqual(try calculate(three), ["材料:1個"])
        XCTAssertEqual(try calculate(data([a], dishes: [(0, 1, 1)])), ["材料:0.33個"])
    }

    // S-034〜S-037：表示の丸め
    func testDisplayRounding() {
        func decimal(_ s: String) -> Decimal { Decimal(string: s, locale: Locale(identifier: "en_US_POSIX"))! }
        XCTAssertEqual(["0.125", "0.124", "2.005", "1.50", "2.00", "0.004", "0.005", "1500"].map { QuantityDisplay.text(decimal($0)) },
                       ["0.13", "0.12", "2.01", "1.5", "2", "0.01未満", "0.01", "1500"])
    }

    func testSumsBeforeRounding() throws {
        let a = numericRecipe(1, [("材料", "0.004", "g"), ("材料", "0.004", "g"), ("材料", "0.004", "g"), ("別", "0.1", "g"), ("別", "0.2", "g")])
        let result = data([a], dishes: [(0, 2, 1)])
        XCTAssertEqual(try calculate(result), ["材料:0.01g", "別:0.3g"])
        XCTAssertEqual(try quantities(result), ["0.012", "0.3"])
    }

    // S-039：合算の順序が固定され、同じデータからは同じ結果になる（料理の登録順を変えても同じ）
    func testDeterministicOrder() throws {
        let a = numericRecipe(1, servings: 3, [("材料", "1", "個")])
        let b = numericRecipe(2, servings: 7, [("材料", "1", "個")])
        let first = data([a, b], dishes: [(0, 1, 1), (1, 1, 2), (0, 2, 3)])
        let reordered = AppData(recipes: [b, a], plans: [WeeklyPlanRecord(id: TestData.id(800), weekKey: Self.week,
                                                                          dishes: first.plans[0].dishes.reversed())])
        XCTAssertEqual(try quantities(first), try quantities(first))
        XCTAssertEqual(try quantities(first), try quantities(reordered))
    }

    // S-033：前後に空白のある単位は、入力の検証で除去してから既知単位として換算する
    func testTrimmedUnitIsConverted() throws {
        let input = RecipeInput(id: TestData.id(1), name: "R", baselineServings: "2", referenceURL: "", notes: "", ingredients: [
            RecipeIngredientInput(id: TestData.id(11), ingredientName: "肉", quantityType: "numeric", amount: "1", unit: " g"),
            RecipeIngredientInput(id: TestData.id(12), ingredientName: "肉", quantityType: "numeric", amount: "1", unit: "kg　"),
            RecipeIngredientInput(id: TestData.id(13), ingredientName: "肉", quantityType: "numeric", amount: "1", unit: "g"),
        ])
        let recipe = try RecipeInputValidation.validate(input)
        XCTAssertEqual(try calculate(data([recipe], dishes: [(0, 2, 1)])), ["肉:1002g"])
    }

    // 保存されている材料の数量が不正なら、計算を失敗にする（推測で補正しない。data-design 3.1）
    func testInvalidStoredAmountFailsCalculation() {
        let a = numericRecipe(1, [("材料", "7.50", "個")])
        XCTAssertThrowsError(try calculate(data([a], dishes: [(0, 2, 1)]))) { error in
            XCTAssertEqual(error as? ShoppingListCalculationError, .invalidIngredientAmount(recipeID: a.id, ingredientID: a.ingredients[0].id))
        }
    }

    // 固定キー：数量を含めず、区切りが名前に含まれても重ならない
    func testItemKey() {
        let one = ShoppingListCalculator.itemKey(weekKey: Self.week, aggregationName: "a1:b", quantityType: "text", discriminator: "c")
        let two = ShoppingListCalculator.itemKey(weekKey: Self.week, aggregationName: "a", quantityType: "text", discriminator: "1:bc")
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(ShoppingListCalculator.itemKey(weekKey: Self.week, aggregationName: "玉ねぎ", quantityType: "numeric", discriminator: "g"),
                       "10:2026-12-283:玉ねぎ7:numeric1:g")
    }

    // 表記ゆれ対応表の整合性：1つの表記が複数の集約名に属さない、集約名がほかのグループの表記にならない、調味料名を含まない
    func testIngredientNameMappingIsConsistent() {
        var owner: [String: String] = [:]
        for group in IngredientNameMapping.groups {
            for name in [group.name] + group.variants {
                XCTAssertNil(owner[name], "「\(name)」が「\(owner[name] ?? "")」と「\(group.name)」の両方にある")
                owner[name] = group.name
            }
        }
        for seasoning in DatabaseSchema.initialSeasonings + ["醤油", "味噌", "みそ", "酒", "酢", "油"] {
            XCTAssertNil(IngredientNameMapping.table[seasoning], "調味料名「\(seasoning)」を表に入れない")
        }
        XCTAssertEqual(IngredientNameMapping.aggregationName(for: "タマネギ"), "玉ねぎ")
        XCTAssertEqual(IngredientNameMapping.aggregationName(for: "鶏胸肉"), "鶏むね肉")
        XCTAssertEqual(IngredientNameMapping.aggregationName(for: "薄力粉"), "薄力粉", "対応表にない名前はそのまま")
    }

    // 表示：保存値が不正な項目は数量を推測して表示しない
    func testInvalidStoredShoppingQuantityIsNotDisplayed() {
        for bad in ["0", "1.50", "abc", "-1"] {
            let item = ShoppingListItemRecord(itemKey: "k", aggregationName: "a", quantityType: "numeric", numericQuantity: bad, unit: "g", textQuantity: nil)
            XCTAssertNil(QuantityDisplay.itemText(item), bad)
        }
    }
}
