//
//  RecipeEditingTests.swift
//  週献立めも
//
//  第1段階（第3段階b・c）：S-03 の入力の状態と、AppModel からのレシピの登録・更新・削除の単体テスト
//  R-001・R-004・R-007〜R-009・R-012・R-021〜R-025 のデータの部分を確かめる（画面の操作の確認は、テスト工程で R の各行として行う）。
//

import XCTest
@testable import WeeklyMenu

@MainActor
final class RecipeEditingTests: XCTestCase {

    private var environment: AppTestEnvironment?

    override func tearDown() async throws {
        await MainActor.run { environment?.cleanUp() }
        environment = nil
    }

    private func makeEnvironment(seedInitialData: Bool = false) async throws -> AppTestEnvironment {
        let environment = try await AppTestEnvironment(seedInitialData: seedInitialData)
        self.environment = environment
        return environment
    }

    // MARK: - 入力の状態（RecipeEditForm）

    func testNewFormValidatesAllFieldsTogether() {
        var form = RecipeEditForm()
        form.rows = [.new(), .new()]
        form.rows[1].quantityType = "text"
        guard case let .invalid(errors, unfixed) = form.validate() else { return XCTFail("空の入力は保存しない") }
        XCTAssertEqual(errors, [.nameEmpty, .servingsInvalid, .ingredientNameEmpty(index: 0), .numericAmount(index: 0, .invalidFormat),
                                .unitEmpty(index: 0), .ingredientNameEmpty(index: 1), .textAmountEmpty(index: 1)],
                       "最初の誤りで止めず、すべての誤りを返す")
        XCTAssertEqual(unfixed, [])
    }

    func testValidFormProducesRecordWithRowOrder() {
        var form = RecipeEditForm()
        form.name = " 肉じゃが　"
        form.baselineServings = "０２"
        form.rows = [.new(), .new()]
        form.rows[0].ingredientName = "じゃがいも"
        form.setNumericAmount("300.0", rowID: form.rows[0].id)
        form.rows[0].unit = "g"
        form.rows[1].ingredientName = "塩"
        form.rows[1].quantityType = "text"
        form.rows[1].textAmount = "少々"
        form.rows[1].unit = "使わない"
        guard case let .valid(record) = form.validate() else { return XCTFail("正しい入力") }
        XCTAssertEqual(record.name, "肉じゃが")
        XCTAssertEqual(record.baselineServings, 2)
        XCTAssertEqual(record.ingredients.map(\.ingredientName), ["じゃがいも", "塩"])
        XCTAssertEqual(record.ingredients.map(\.displayOrder), [0, 1])
        XCTAssertEqual(record.ingredients[0].numericAmount, "300")
        XCTAssertNil(record.ingredients[1].unit, "文字数量では単位を保存しない")
    }

    func testFormKeepsBothAmountFieldsWhenSwitchingType() {
        var form = RecipeEditForm()
        form.rows = [.new()]
        form.setNumericAmount("2", rowID: form.rows[0].id)
        form.rows[0].quantityType = "text"
        form.rows[0].textAmount = "適量"
        form.rows[0].quantityType = "numeric"
        XCTAssertEqual(form.rows[0].numericAmount, "2", "種別を切り替えても入力は残る")
        XCTAssertEqual(form.input.ingredients[0].amount, "2", "検証には今の種別の欄を渡す")
    }

    // R-021〜R-025：保存値が不正な材料は、修正するまで保存しない（「7.50」は通常の入力規則では受け付けられる値）
    func testStoredInvalidAmountMustBeEditedBeforeSaving() {
        let recipe = TestData.recipe(1, "カレー", [TestData.numeric(11, "玉ねぎ", "7.50", "個", order: 0),
                                                 TestData.numeric(12, "にんじん", "1", "本", order: 1)])
        var form = RecipeEditForm(recipe: recipe)
        XCTAssertTrue(form.rows[0].hasUnfixedStoredAmount, "読み込み時に不正と判定する")
        XCTAssertFalse(form.rows[1].hasUnfixedStoredAmount)
        XCTAssertEqual(form.rows[0].numericAmount, "7.50", "保存値を補正しない")
        guard case let .invalid(errors, unfixed) = form.validate() else { return XCTFail("修正しないまま保存しない") }
        XCTAssertEqual(errors, [])
        XCTAssertEqual(unfixed, [0])

        form.setNumericAmount("7.5", rowID: form.rows[0].id)
        guard case let .valid(record) = form.validate() else { return XCTFail("修正すれば保存できる") }
        XCTAssertEqual(record.ingredients[0].numericAmount, "7.5")
        XCTAssertEqual(record.ingredients[1].numericAmount, "1", "ほかの材料は変えない")
    }

    func testOpeningExistingRecipeHasNoChanges() {
        let recipe = TestData.recipe(1, "カレー", [TestData.text(11, "塩", "少々", order: 0)])
        XCTAssertEqual(RecipeEditForm(recipe: recipe), RecipeEditForm(recipe: recipe), "開いただけでは変更ありにならない")
        XCTAssertEqual(RecipeEditForm(recipe: recipe).input.ingredients[0].amount, "少々")
    }

    // MARK: - AppModel からの保存

    func testAddUpdateDeleteRecipe() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let curry = TestData.recipe(1, "カレー", [TestData.numeric(11, "玉ねぎ", "2", "個", order: 0)])
        let status = await model.addRecipe(curry)
        XCTAssertEqual(status, .committed)
        XCTAssertEqual(model.recipes, [curry], "保存のあとに読み直した内容を表示する")

        // 同じ名前のレシピも別のレシピとして登録できる（R-008）
        let second = TestData.recipe(2, "カレー")
        let addSecond = await model.addRecipe(second)
        XCTAssertEqual(addSecond, .committed)
        XCTAssertEqual(model.recipes.map(\.id), [curry.id, second.id])

        let renamed = RecipeRecord(id: curry.id, name: "ビーフカレー", baselineServings: 4, referenceURL: "https://example.com",
                                   notes: "メモ", ingredients: [TestData.numeric(12, "牛肉", "300", "g", order: 0)])
        let update = await model.updateRecipe(renamed)
        XCTAssertEqual(update, .committed)
        XCTAssertEqual(model.data.recipe(id: curry.id), renamed)

        let delete = await model.deleteRecipe(id: second.id)
        XCTAssertEqual(delete, .committed)
        XCTAssertEqual(model.recipes.map(\.id), [curry.id])
        XCTAssertEqual(try environment.query("SELECT count(*) FROM recipe"), [["1"]])
    }

    // 確定しなかった保存は、画面の状態を変えない（入力は画面側に残る。D-001 のデータの部分）
    func testRejectedSaveKeepsCurrentData() async throws {
        let environment = try await makeEnvironment()
        let model = environment.model
        let curry = TestData.recipe(1, "カレー")
        let first = await model.addRecipe(curry)
        XCTAssertEqual(first, .committed)
        // 同じIDのレシピを登録しようとすると主キーの重複で取り消される
        let duplicate = await model.addRecipe(TestData.recipe(1, "別の名前"))
        XCTAssertEqual(duplicate, .notCommitted)
        XCTAssertEqual(model.recipes, [curry])
        XCTAssertNil(model.writeStopReason, "確定していないことが確かめられた場合は書き込みを止めない")
    }

    func testDeletingMissingRecipeIsNotCommitted() async throws {
        let environment = try await makeEnvironment()
        let status = await environment.model.deleteRecipe(id: TestData.id(99))
        XCTAssertEqual(status, .notCommitted)
    }

    // MARK: - 初期の調味料（data-design 7章）

    func testInitialSeasoningsAreSeededOnlyForNewDatabase() async throws {
        let environment = try await makeEnvironment(seedInitialData: true)
        XCTAssertEqual(Set(environment.model.data.seasonings.map(\.name)), ["塩", "砂糖", "こしょう", "しょうゆ", "みりん"])
        XCTAssertTrue(environment.model.data.seasonings.allSatisfy { $0.sourceType == "initial" })

        // 既存のデータベースを開き直しても、もう一度は入れない（削除した調味料も戻さない）
        try environment.execute("DELETE FROM seasoning WHERE seasoning_name = '塩'")
        let reopened = try Database(path: environment.choice.file.path, seedInitialData: true)
        let names = try await reopened.read(AppDataStore.loadSeasonings).map(\.name)
        XCTAssertEqual(Set(names), ["砂糖", "こしょう", "しょうゆ", "みりん"])
    }
}
