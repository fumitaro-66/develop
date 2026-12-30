//
//  BackupRestoreTests.swift
//  週献立めも
//
//  第5段階：バックアップの書き出しと復元の単体テスト
//  test-design B-001・B-003・B-005〜B-017 のデータの部分（ファイル選択のUIと B-002・B-004 の画面の操作は、テスト工程で確かめる）
//

import XCTest
@testable import WeeklyMenu

@MainActor
final class BackupRestoreTests: XCTestCase {

    private var environment: AppTestEnvironment?

    override func tearDown() async throws {
        await MainActor.run { environment?.cleanUp() }
        environment = nil
    }

    private static let weekA = "2026-12-21"
    private static let weekB = "2026-12-28"

    private let curry = TestData.recipe(1, "カレー", servings: 3, [TestData.numeric(11, "玉葱", "1", "個", order: 0),
                                                               TestData.numeric(12, "牛肉", "0.123456789", "kg", order: 1),
                                                               TestData.text(13, "黒こしょう", "少々", order: 2),
                                                               TestData.numeric(14, "塩", "1", "g", order: 3)])
    private let salad = TestData.recipe(2, "サラダ", servings: 1, [TestData.numeric(21, "きゅうり", "12345.6789012345", "g", order: 0),
                                                               TestData.numeric(22, "トマト", "0.1", "個", order: 1)])

    // 2つの週に献立があり、購入済み・手動削除の状態があるデータ
    private func makeEnvironment() async throws -> AppTestEnvironment {
        let environment = try await AppTestEnvironment(seedInitialData: true)
        self.environment = environment
        let model = environment.model
        _ = await model.addRecipe(curry)
        _ = await model.addRecipe(salad)
        model.selectedWeekKey = Self.weekA
        _ = await model.addDish(recipe: curry, weekday: 1)
        // 基準3人分を1人分で使い、1÷3の38桁の数量を作る
        let dish = try XCTUnwrap(model.dishes(weekKey: Self.weekA, weekday: 1).first)
        _ = await model.changeServings(dishID: dish.id, input: "1")
        _ = await model.addDish(recipe: salad, weekday: 2)
        model.selectedWeekKey = Self.weekB
        _ = await model.addDish(recipe: curry, weekday: 3)
        let entries = try XCTUnwrap(model.data.shoppingList(weekKey: Self.weekA)?.entries)
        _ = await model.setPurchased(true, weekKey: Self.weekA, itemKey: entries[0].item.itemKey)
        _ = await model.setManuallyRemoved(true, weekKey: Self.weekA, itemKey: entries[2].item.itemKey)
        return environment
    }

    private func exportedJSON(_ model: AppModel) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try model.makeBackupData()) as? [String: Any])
    }

    // 現行データが変わっていないことを、保存先から読み直して確かめる（needsRecalculation を含む）
    private func assertUnchanged(_ environment: AppTestEnvironment, from before: AppData, file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(environment.model.data, before, "画面の状態", file: file, line: line)
        try await environment.reload()
        XCTAssertEqual(environment.model.data, before, "保存先", file: file, line: line)
    }

    // 書き出したJSONを書き換えて、検証に通るかを確かめる
    private func validate(_ json: [String: Any]) -> BackupValidationError? {
        do {
            _ = try BackupCodec.decodeAndValidate(try JSONSerialization.data(withJSONObject: json))
            return nil
        } catch {
            return error as? BackupValidationError
        }
    }

    private func modified(_ json: [String: Any], _ key: String, index: Int = 0, _ field: String, _ value: Any?) -> [String: Any] {
        var json = json
        var array = json[key] as! [[String: Any]]
        array[index][field] = value
        json[key] = array
        return json
    }

    // MARK: - 書き出し

    // B-001・B-012：対象データと形式の版を含み、表記ゆれ対応表を含まない。数量は文字列型
    func testExportContents() async throws {
        let environment = try await makeEnvironment()
        let json = try exportedJSON(environment.model)
        XCTAssertEqual(json["formatVersion"] as? Int, 1)
        XCTAssertEqual(Set(json.keys), ["formatVersion", "exportedAt", "recipes", "recipeIngredients", "weeklyPlans", "plannedDishes",
                                        "seasoningDictionary", "shoppingListStates"])
        XCTAssertEqual((json["recipes"] as? [Any])?.count, 2)
        XCTAssertEqual((json["recipeIngredients"] as? [Any])?.count, 6)
        XCTAssertEqual((json["weeklyPlans"] as? [Any])?.count, 2)
        XCTAssertEqual((json["plannedDishes"] as? [Any])?.count, 3)
        XCTAssertEqual((json["seasoningDictionary"] as? [Any])?.count, 5)
        XCTAssertEqual((json["shoppingListStates"] as? [Any])?.count, 2, "既定の状態は書き出さない")
        let amounts = (json["recipeIngredients"] as! [[String: Any]]).compactMap { $0["numericAmount"] }
        XCTAssertTrue(amounts.allSatisfy { $0 is String }, "数量はJSONの文字列型")
        XCTAssertTrue(amounts.contains { $0 as? String == "12345.6789012345" })
        let text = String(data: try environment.model.makeBackupData(), encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("ingredientNameMappings"))
    }

    // 保存されている買い物リストの数量が不正なら、書き出しは失敗し、データは変わらない
    func testExportFailsForInvalidShoppingQuantity() async throws {
        let environment = try await makeEnvironment()
        try environment.execute("UPDATE shopping_list_item SET numeric_quantity = '1.50' WHERE rowid = (SELECT min(rowid) FROM shopping_list_item WHERE quantity_type = 'numeric')")
        try await environment.reload()
        let before = environment.model.data
        XCTAssertThrowsError(try environment.model.makeBackupData()) { error in
            XCTAssertEqual(error as? BackupExportError, .invalidShoppingListQuantity(weekKey: Self.weekA))
        }
        try await assertUnchanged(environment, from: before)
    }

    // MARK: - 復元

    // B-003・B-007・B-012：書き出したものを別のデータの上に復元すると、データ・参照関係・状態がそのまま戻る
    func testRoundTripRestore() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let exported = try model.makeBackupData()
        let original = model.data
        // 復元前に、別のデータに変える
        _ = await model.deleteRecipe(id: salad.id)
        _ = await model.addSeasoning("こめ油")
        XCTAssertNotEqual(model.data, original)

        let document = try BackupCodec.decodeAndValidate(exported)
        let result = await model.restore(document)
        XCTAssertEqual(result, .restored(unmatchedStates: 0), "状態はすべて復元される")
        XCTAssertEqual(model.data, original, "データ・参照関係・状態・needsRecalculation が書き出し前と一致する")
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.weekA)?.entries.first?.item.aggregationName, "玉ねぎ",
                       "復元後の再計算ではアプリ内の表記ゆれ対応表を使う")
    }

    // B-007：1÷3 のような38桁の数量も、正規化済み10進文字列の完全一致で照合される
    func testThirtyEightDigitQuantityMatches() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let item = try XCTUnwrap(model.data.shoppingList(weekKey: Self.weekA)?.entries.first { $0.item.aggregationName == "玉ねぎ" })
        XCTAssertEqual(item.item.numericQuantity, "0.33333333333333333333333333333333333333")
        let result = await model.restore(try BackupCodec.decodeAndValidate(try model.makeBackupData()))
        XCTAssertEqual(result, .restored(unmatchedStates: 0))
        XCTAssertEqual(model.data.shoppingList(weekKey: Self.weekA)?.entries.first?.purchased, true)
    }

    // B-008・B-013：固定キーや数量が一致しない状態は復元せず、件数を数える（38桁目だけが違う値も一致としない）
    func testUnmatchedStatesAreCounted() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        var json = try exportedJSON(model)
        var states = json["shoppingListStates"] as! [[String: Any]]
        states[0]["quantity"] = "0.33333333333333333333333333333333333334"
        states[1]["itemKey"] = "存在しないキー"
        json["shoppingListStates"] = states
        let document = try BackupCodec.decodeAndValidate(try JSONSerialization.data(withJSONObject: json))
        let result = await model.restore(document)
        XCTAssertEqual(result, .restored(unmatchedStates: 2), "復元は成功し、一致しない状態の件数を返す")
        XCTAssertTrue(model.data.shoppingLists.flatMap(\.entries).allSatisfy { !$0.purchased && !$0.manuallyRemoved })
    }

    // B-005・B-006・B-010・B-011・B-014〜B-017：不正なファイルは検証で拒否し、現行データは変わらない
    func testInvalidFilesAreRejected() async throws {
        let environment = try await makeEnvironment()
        let json = try exportedJSON(environment.model)
        let before = environment.model.data

        XCTAssertEqual(try? BackupCodec.decodeAndValidate(Data("{".utf8)), nil)
        XCTAssertThrowsError(try BackupCodec.decodeAndValidate(Data("not json".utf8))) {
            XCTAssertEqual($0 as? BackupValidationError, .notBackupFile)
        }
        var future = json
        future["formatVersion"] = 2
        XCTAssertEqual(validate(future), .unsupportedVersion(2))

        let recipeID = (json["recipes"] as! [[String: Any]])[0]["id"]!
        let cases: [(String, [String: Any], BackupValidationError)] = [
            ("参照先のないレシピ", modified(json, "plannedDishes", "recipeID", TestData.id(999)), .brokenReference("plannedDishes.recipeID")),
            ("参照先のない週", modified(json, "plannedDishes", "planID", TestData.id(999)), .brokenReference("plannedDishes.planID")),
            ("材料の参照先", modified(json, "recipeIngredients", "recipeID", TestData.id(999)), .brokenReference("recipeIngredients.recipeID")),
            ("IDの重複", modified(json, "recipes", index: 1, "id", recipeID), .duplicateID("recipes.id")),
            ("週キーの重複", modified(json, "weeklyPlans", index: 1, "weekKey", Self.weekA), .duplicateID("weeklyPlans.weekKey")),
            ("週キーの形式", modified(json, "weeklyPlans", "weekKey", "2026/12/21"), .invalidValue("weeklyPlans.weekKey")),
            ("月曜日でない週キー", modified(json, "weeklyPlans", "weekKey", "2026-12-22"), .invalidValue("weeklyPlans.weekKey")),
            ("人数0", modified(json, "plannedDishes", "servings", 0), .invalidValue("plannedDishes.servings")),
            ("基準人数100", modified(json, "recipes", "baselineServings", 100), .invalidValue("recipes.baselineServings")),
            ("数量0", modified(json, "recipeIngredients", "numericAmount", "0"), .invalidValue("recipeIngredients.numericAmount")),
            ("数量が負", modified(json, "recipeIngredients", "numericAmount", "-1"), .invalidValue("recipeIngredients.numericAmount")),
            ("99999超", modified(json, "recipeIngredients", "numericAmount", "99999.1"), .invalidValue("recipeIngredients.numericAmount")),
            ("21文字", modified(json, "recipeIngredients", "numericAmount", "1.0000000000000000001"), .invalidValue("recipeIngredients.numericAmount")),
            ("カンマ", modified(json, "recipeIngredients", "numericAmount", "1,000"), .invalidValue("recipeIngredients.numericAmount")),
            ("指数", modified(json, "recipeIngredients", "numericAmount", "1e3"), .invalidValue("recipeIngredients.numericAmount")),
            (".5", modified(json, "recipeIngredients", "numericAmount", ".5"), .invalidValue("recipeIngredients.numericAmount")),
            ("5.", modified(json, "recipeIngredients", "numericAmount", "5."), .invalidValue("recipeIngredients.numericAmount")),
            ("正規化されていない", modified(json, "recipeIngredients", "numericAmount", "07.5"), .invalidValue("recipeIngredients.numericAmount")),
            ("数値型の数量", modified(json, "recipeIngredients", "numericAmount", 1), .invalidValue("recipeIngredients.0.numericAmount")),
            ("状態の数量 abc", modified(json, "shoppingListStates", "quantity", "abc"), .invalidValue("shoppingListStates.quantity")),
            ("状態の数量 1e3", modified(json, "shoppingListStates", "quantity", "1e3"), .invalidValue("shoppingListStates.quantity")),
            ("状態の数量 7.50", modified(json, "shoppingListStates", "quantity", "7.50"), .invalidValue("shoppingListStates.quantity")),
            ("状態の数量 0", modified(json, "shoppingListStates", "quantity", "0"), .invalidValue("shoppingListStates.quantity")),
            ("状態の数量 0.0", modified(json, "shoppingListStates", "quantity", "0.0"), .invalidValue("shoppingListStates.quantity")),
            ("状態の数量 0.00", modified(json, "shoppingListStates", "quantity", "0.00"), .invalidValue("shoppingListStates.quantity")),
            ("必須の項目がない", modified(json, "recipes", "name", nil), .invalidValue("recipes.0.name")),
            ("調味料名の重複", modified(json, "seasoningDictionary", index: 1, "seasoningName",
                                   (json["seasoningDictionary"] as! [[String: Any]])[0]["seasoningName"]!), .duplicateID("seasoningDictionary.seasoningName")),
        ]
        for (name, file, expected) in cases {
            XCTAssertEqual(validate(file), expected, name)
        }
        // 状態の数量の型（文字数量を含む）。状態の数量が数値型なら型の誤り
        XCTAssertEqual(validate(modified(json, "shoppingListStates", "quantity", 0.5)), .invalidValue("shoppingListStates.0.quantity"))
        try await assertUnchanged(environment, from: before)
    }

    // B-009：復元中の再計算の失敗と、保存の失敗では、復元全体を取り消して現行データを変えない
    func testRestoreFailuresKeepCurrentData() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let good = try BackupCodec.decodeAndValidate(try model.makeBackupData())
        _ = await model.addSeasoning("こめ油")
        let before = model.data

        // 再計算の失敗：検証を通さずに、不正な数量を含む内容を渡す（通常の手順では検証で拒否される）
        let broken = BackupDocument(formatVersion: 1, exportedAt: good.exportedAt, recipes: good.recipes,
                                    recipeIngredients: good.recipeIngredients.map {
                                        $0.quantityType == "numeric"
                                            ? .init(id: $0.id, recipeID: $0.recipeID, ingredientName: $0.ingredientName, quantityType: "numeric",
                                                    numericAmount: "7.50", unit: $0.unit, textAmount: nil, displayOrder: $0.displayOrder)
                                            : $0 },
                                    weeklyPlans: good.weeklyPlans, plannedDishes: good.plannedDishes,
                                    seasoningDictionary: good.seasoningDictionary, shoppingListStates: good.shoppingListStates)
        let calculation = await model.restore(broken)
        XCTAssertEqual(calculation, .calculationFailed)
        try await assertUnchanged(environment, from: before)

        // 保存の失敗：テスト用のデータベースだけに作るトリガーで、復元の途中の挿入を失敗させる
        try environment.execute("CREATE TRIGGER test_fail_restore BEFORE INSERT ON planned_dish WHEN NEW.weekday = 3 BEGIN SELECT RAISE(ABORT, 'test'); END")
        let saving = await model.restore(good)
        XCTAssertEqual(saving, .notSaved(.notCommitted))
        try await assertUnchanged(environment, from: before)
    }
}
