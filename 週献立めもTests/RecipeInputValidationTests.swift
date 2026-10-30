//
//  RecipeInputValidationTests.swift
//  週献立めも
//
//  V-001〜V-008：レシピの入力の検証の単体テスト（ドメイン層）
//  test-design V-001〜V-008、data-design 3.1「人数の入力」「レシピの入力の検証」
//
//  データベースは使わない。R の行（画面の確認）の結果はここでは記録しない。
//

import XCTest
@testable import WeeklyMenu

final class RecipeInputValidationTests: XCTestCase {

    private static let recipeID = "00000000-0000-0000-0000-0000000000a1"

    // MARK: - 補助

    private static func row(_ index: Int = 1, name: String = "じゃがいも", type: String = "numeric",
                            amount: String = "3", unit: String = "個") -> RecipeIngredientInput {
        RecipeIngredientInput(id: String(format: "00000000-0000-0000-0000-%012d", index), ingredientName: name,
                              quantityType: type, amount: amount, unit: unit)
    }

    private static func input(name: String = "肉じゃが", servings: String = "2", url: String = "", notes: String = "",
                              ingredients: [RecipeIngredientInput] = [row()]) -> RecipeInput {
        RecipeInput(id: recipeID, name: name, baselineServings: servings, referenceURL: url, notes: notes, ingredients: ingredients)
    }

    // 検証で投げられた誤りの一覧（通った場合は nil）
    private static func errors(_ input: RecipeInput) -> [RecipeInputError]? {
        do {
            _ = try RecipeInputValidation.validate(input)
            return nil
        } catch let failure as RecipeValidationFailure {
            return failure.errors
        } catch {
            XCTFail("RecipeValidationFailure 以外のエラー: \(error)")
            return nil
        }
    }

    // 1つの材料行だけを検証し、検証済みの材料を返す
    private static func validatedRow(_ row: RecipeIngredientInput, file: StaticString = #filePath, line: UInt = #line) throws -> RecipeIngredientRecord {
        let record = try RecipeInputValidation.validate(input(ingredients: [row]))
        return try XCTUnwrap(record.ingredients.first, file: file, line: line)
    }

    // MARK: - V-001 レシピ名

    func testV001_RecipeName() throws {
        XCTAssertEqual(try RecipeInputValidation.validate(Self.input(name: "肉じゃが")).name, "肉じゃが")
        for empty in ["", " ", "　", " 　 "] {
            XCTAssertEqual(Self.errors(Self.input(name: empty)), [.nameEmpty], "「\(empty)」はレシピ名のエラー")
        }
        XCTAssertEqual(try RecipeInputValidation.validate(Self.input(name: "　肉じゃが ")).name, "肉じゃが", "前後の半角・全角空白を除去する")
        XCTAssertEqual(try RecipeInputValidation.validate(Self.input(name: "肉 じゃが")).name, "肉 じゃが", "名前の中の空白は残る")
    }

    // MARK: - V-002 人数

    func testV002_Servings() throws {
        let valid: [(String, Int)] = [("1", 1), ("99", 99), ("１２", 12), ("05", 5), ("０５", 5), (" 3　", 3)]
        for (text, expected) in valid {
            XCTAssertEqual(try RecipeInputValidation.normalizedServings(text), expected, "「\(text)」")
        }
        for text in ["0", "00", "100", "-1", "1.5", "a", ""] {
            XCTAssertThrowsError(try RecipeInputValidation.normalizedServings(text), "「\(text)」はエラー") { error in
                XCTAssertEqual(error as? ServingsInputError, .invalid)
            }
        }
        XCTAssertEqual(try RecipeInputValidation.validate(Self.input(servings: "０５")).baselineServings, 5)
        XCTAssertEqual(Self.errors(Self.input(servings: "100")), [.servingsInvalid], "基準人数が誤っていると、基準人数のエラー")
    }

    // MARK: - V-003 材料名

    func testV003_IngredientName() throws {
        for empty in ["", " ", "　"] {
            XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(1), Self.row(2, name: empty)])), [.ingredientNameEmpty(index: 1)],
                           "「\(empty)」は、その行の番号付きの材料名のエラー")
        }
        XCTAssertEqual(try Self.validatedRow(Self.row(name: "　玉ねぎ ")).ingredientName, "玉ねぎ")
        XCTAssertEqual(try Self.validatedRow(Self.row(name: "新 玉ねぎ")).ingredientName, "新 玉ねぎ", "名前の中の空白は残る")
    }

    // MARK: - V-004 数値数量

    func testV004_NumericAmount() throws {
        let twenty = "1.000000000000000001"                       // 20文字ちょうど
        let twentyOne = "1.0000000000000000001"                   // 21文字
        let fullWidthTwenty = "１．" + String(repeating: "０", count: 17) + "１"   // 全角で20文字
        // R-005の値と21文字：その行の番号付きのエラーに、NumericQuantity が返すエラーの種類がそのまま含まれる
        let invalid = ["", "0", "0.000", "-1", "100000", "99999.01", "1,000", "1..2", "1e3", ".5", "5.", "+1", "abc", twentyOne]
        for amount in invalid {
            var expected: NumericQuantityError?
            XCTAssertThrowsError(try NumericQuantity.normalizedInput(amount)) { expected = $0 as? NumericQuantityError }
            let kind = try XCTUnwrap(expected, "「\(amount)」は NumericQuantity でエラー")
            XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(1), Self.row(2, amount: amount)])), [.numericAmount(index: 1, kind)],
                           "「\(amount)」は行1の数値数量のエラー（\(kind)）")
        }
        XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(amount: "100000")])), [.numericAmount(index: 0, .exceedsMaximum)])
        XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(amount: twentyOne)])), [.numericAmount(index: 0, .tooLong)])
        // R-014とR-019の値：正規化済み10進文字列で通る（小数点以下は切り捨てられない）
        let valid: [(String, String)] = [("0.01", "0.01"), ("0.5", "0.5"), ("99999", "99999"), ("１２０", "120"), ("０．５", "0.5"),
                                         ("0.123456789", "0.123456789"), ("007.50", "7.5"), ("99999.000", "99999"),
                                         (twenty, twenty), (fullWidthTwenty, twenty), (" \(twenty)　", twenty)]
        for (amount, expected) in valid {
            let ingredient = try Self.validatedRow(Self.row(amount: amount))
            XCTAssertEqual(ingredient.numericAmount, expected, "「\(amount)」")
            XCTAssertNil(ingredient.textAmount)
        }
    }

    // MARK: - V-005 単位

    func testV005_Unit() throws {
        XCTAssertEqual(try Self.validatedRow(Self.row(unit: "ｇ")).unit, "ｇ", "入力した表記のまま")
        XCTAssertEqual(try Self.validatedRow(Self.row(unit: "大さじ")).unit, "大さじ")
        XCTAssertEqual(try Self.validatedRow(Self.row(unit: " g　")).unit, "g", "前後の空白を除去する")
        for empty in ["", " ", "　"] {
            XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(1), Self.row(2, unit: empty)])), [.unitEmpty(index: 1)],
                           "「\(empty)」は、その行の番号付きの単位のエラー")
        }
    }

    // MARK: - V-006 文字数量

    func testV006_TextAmount() throws {
        for (amount, expected) in [("少々", "少々"), ("適量", "適量"), (" 少々　", "少々")] {
            let ingredient = try Self.validatedRow(Self.row(type: "text", amount: amount, unit: "g"))
            XCTAssertEqual(ingredient.textAmount, expected, "「\(amount)」")
            XCTAssertNil(ingredient.numericAmount, "数値数量は保存しない")
            XCTAssertNil(ingredient.unit, "単位の欄に値があっても保存しない")
        }
        for empty in ["", " ", "　"] {
            XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(1), Self.row(2, type: "text", amount: empty)])), [.textAmountEmpty(index: 1)],
                           "「\(empty)」は、その行の番号付きの文字数量のエラー")
        }
    }

    // MARK: - V-007 数量種別・参考URL・メモ

    func testV007_QuantityTypeReferenceURLAndNotes() throws {
        for type in ["number", ""] {
            XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(1), Self.row(2, type: type)])), [.quantityTypeInvalid(index: 1, value: type)],
                           "「\(type)」は、その行の番号と値付きの数量種別のエラー")
        }

        let urls: [(String, String?)] = [("https://example.com", "https://example.com"), ("HTTP://example.com/path", "HTTP://example.com/path"),
                                         ("　https://example.com/a ", "https://example.com/a"), ("", nil), (" 　", nil)]
        for (url, expected) in urls {
            XCTAssertEqual(try RecipeInputValidation.validate(Self.input(url: url)).referenceURL, expected, "「\(url)」")
        }
        for url in ["ftp://example.com", "https:///", "example.com", "abc"] {
            XCTAssertEqual(Self.errors(Self.input(url: url)), [.referenceURLInvalid], "「\(url)」は参考URLのエラー")
        }

        XCTAssertNil(try RecipeInputValidation.validate(Self.input(notes: "")).notes, "空欄だけがメモなし")
        XCTAssertEqual(try RecipeInputValidation.validate(Self.input(notes: " 　")).notes, " 　", "空白だけの文字列はそのまま")
        XCTAssertEqual(try RecipeInputValidation.validate(Self.input(notes: " 甘めに　")).notes, " 甘めに　", "前後の空白も除去しない")
    }

    // MARK: - V-008 まとめた検証と検証済みの値

    func testV008_CombinedValidationAndValidatedRecord() throws {
        let existingID = "00000000-0000-0000-0000-0000000000b1"
        let newID = "00000000-0000-0000-0000-0000000000c9"
        let rows = [
            RecipeIngredientInput(id: newID, ingredientName: "にんじん", quantityType: "numeric", amount: "1", unit: "本"),
            RecipeIngredientInput(id: existingID, ingredientName: "じゃがいも", quantityType: "numeric", amount: "3", unit: "個"),
            RecipeIngredientInput(id: Self.row(7).id, ingredientName: "しょうゆ", quantityType: "text", amount: "少々", unit: ""),
        ]
        let record = try RecipeInputValidation.validate(Self.input(url: "https://example.com", notes: "メモ", ingredients: rows))
        XCTAssertEqual(record, RecipeRecord(id: Self.recipeID, name: "肉じゃが", baselineServings: 2, referenceURL: "https://example.com", notes: "メモ", ingredients: [
            RecipeIngredientRecord(id: newID, ingredientName: "にんじん", quantityType: "numeric", numericAmount: "1", unit: "本", textAmount: nil, displayOrder: 0),
            RecipeIngredientRecord(id: existingID, ingredientName: "じゃがいも", quantityType: "numeric", numericAmount: "3", unit: "個", textAmount: nil, displayOrder: 1),
            RecipeIngredientRecord(id: Self.row(7).id, ingredientName: "しょうゆ", quantityType: "text", numericAmount: nil, unit: nil, textAmount: "少々", displayOrder: 2),
        ]), "IDがそのまま渡り、displayOrder が入力の行の順に0、1、2になる")

        let empty = try RecipeInputValidation.validate(Self.input(ingredients: []))
        XCTAssertEqual(empty.ingredients, [], "材料0件でも検証済みの値が作られる")

        // レシピ名・基準人数・参考URLと、2つの材料行（行1：材料名・数量・単位、行2：数量種別）に同時に誤りがある
        let combined = Self.input(name: " ", servings: "0", url: "ftp://example.com", ingredients: [
            Self.row(1),
            Self.row(2, name: "", amount: "abc", unit: ""),
            Self.row(3, type: "number"),
        ])
        XCTAssertEqual(Self.errors(combined), [
            .nameEmpty, .servingsInvalid, .referenceURLInvalid,
            .ingredientNameEmpty(index: 1), .numericAmount(index: 1, .invalidFormat), .unitEmpty(index: 1),
            .quantityTypeInvalid(index: 2, value: "number"),
        ], "すべての誤りが、レシピ名、基準人数、参考URL、材料（行の順。行の中では材料名、数量種別、数量、単位）の順に返る")

        // すべての項目が空欄の材料行は自動で削除されず、誤りになる
        let blankRow = RecipeIngredientInput(id: Self.row(4).id, ingredientName: "", quantityType: "numeric", amount: "", unit: "")
        XCTAssertEqual(Self.errors(Self.input(ingredients: [Self.row(1), blankRow])), [
            .ingredientNameEmpty(index: 1), .numericAmount(index: 1, .invalidFormat), .unitEmpty(index: 1),
        ])
    }
}
