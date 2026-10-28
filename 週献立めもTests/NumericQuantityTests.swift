//
//  NumericQuantityTests.swift
//  週献立めも
//
//  Q-001〜Q-007：数値数量の検証処理の単体テスト（第1段階）
//  test-design Q-001〜Q-007、data-design 3.1
//

import XCTest
@testable import WeeklyMenu

final class NumericQuantityTests: XCTestCase {

    private static let posix = Locale(identifier: "en_US_POSIX")

    // 20文字ちょうど・21文字の正規化済みの値
    private static let twentyCharacters = "1.000000000000000001"
    private static let twentyOneCharacters = "1.0000000000000000001"
    // 1÷3の38桁の値（40文字）
    private static let oneThird = "0." + String(repeating: "3", count: 38)
    // 有効数字41桁の正規化済みの値
    private static let fortyOneDigits = "1." + String(repeating: "0", count: 39) + "1"

    private func assertError(
        _ expected: NumericQuantityError, _ input: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: (String) throws -> Any
    ) {
        XCTAssertThrowsError(try body(input), "「\(input)」", file: file, line: line) { error in
            XCTAssertEqual(error as? NumericQuantityError, expected, "「\(input)」", file: file, line: line)
        }
    }

    private func record(_ lines: [String]) {
        let text = lines.joined(separator: "\n")
        print(text)
        let attachment = XCTAttachment(string: text)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - Q-001 入力の正規化

    func testQ001_NormalizedInput() throws {
        let accepted = [
            ("007.50", "7.5"),
            ("99999.000", "99999"),
            ("05", "5"),
            ("０．５", "0.5"),
            (" 7.5\u{3000}", "7.5"),
            (Self.twentyCharacters, Self.twentyCharacters),
        ]
        for (input, expected) in accepted {
            XCTAssertEqual(try NumericQuantity.normalizedInput(input), expected, "「\(input)」")
        }

        let rejected: [(String, NumericQuantityError)] = [
            (Self.twentyOneCharacters, .tooLong),
            (".5", .invalidFormat), ("5.", .invalidFormat), ("1,000", .invalidFormat),
            ("1e3", .invalidFormat), ("1..2", .invalidFormat), ("+1", .invalidFormat),
            ("-1", .invalidFormat), ("", .invalidFormat),
            ("0", .notPositive), ("0.000", .notPositive),
            ("100000", .exceedsMaximum),
        ]
        for (input, expected) in rejected {
            assertError(expected, input) { try NumericQuantity.normalizedInput($0) }
        }
    }

    // MARK: - Q-002 材料の保存値（正しい値）

    func testQ002_ValidIngredientAmounts() throws {
        for stored in ["7.5", "0.1", "99999", Self.twentyCharacters] {
            let value = try NumericQuantity.validatedIngredientAmount(stored)
            XCTAssertEqual(value, Decimal(string: stored, locale: Self.posix), "「\(stored)」")
            XCTAssertEqual(value.description, stored, "「\(stored)」")
        }
    }

    // MARK: - Q-003 材料の保存値（不正な値）

    func testQ003_InvalidIngredientAmounts() {
        let rejected: [(String, NumericQuantityError)] = [
            ("7.50", .notNormalized), ("07.5", .notNormalized), ("0.0", .notNormalized),
            ("abc", .invalidFormat), ("1e3", .invalidFormat), (".5", .invalidFormat),
            ("5.", .invalidFormat), ("1,000", .invalidFormat), ("", .invalidFormat),
            (" 7.5", .invalidFormat), ("７.５", .invalidFormat), ("-1", .invalidFormat),
            ("0", .notPositive),
            ("100000", .exceedsMaximum),
        ]
        for (stored, expected) in rejected {
            assertError(expected, stored) { try NumericQuantity.validatedIngredientAmount($0) }
        }
    }

    // MARK: - Q-004 Decimalへの変換と文字列への再変換

    func testQ004_DecimalRoundTrip() throws {
        // ① 材料：20文字以内の値は再変換が一致する（不一致のテストデータは作らない）
        for stored in [Self.twentyCharacters, "12345.6789012345", "0.123456789"] {
            let value = try NumericQuantity.validatedIngredientAmount(stored)
            XCTAssertEqual(value.description, stored, "「\(stored)」")
        }

        // ② 買い物リスト：20文字の上限がないため、手順6の確認まで到達する
        let parsed = Decimal(string: Self.fortyOneDigits, locale: Self.posix)
        record([
            "[Q-004] 有効数字41桁の値: \(Self.fortyOneDigits)",
            "Decimal(string:) の結果: \(parsed.map { "\($0)（値が変わった: \($0.description != Self.fortyOneDigits)）" } ?? "nil")",
        ])
        assertError(.notRepresentable, Self.fortyOneDigits) { try NumericQuantity.validatedShoppingListAmount($0) }
    }

    // MARK: - Q-005 買い物リストの保存値

    func testQ005_ShoppingListAmounts() throws {
        for stored in ["7.5", "100000", Self.oneThird] {
            let value = try NumericQuantity.validatedShoppingListAmount(stored)
            XCTAssertEqual(value.description, stored, "「\(stored)」")
        }

        let rejected: [(String, NumericQuantityError)] = [
            ("0", .notPositive),
            ("7.50", .notNormalized),
            ("abc", .invalidFormat), ("1e3", .invalidFormat), (".5", .invalidFormat), ("", .invalidFormat),
        ]
        for (stored, expected) in rejected {
            assertError(expected, stored) { try NumericQuantity.validatedShoppingListAmount($0) }
        }
    }

    // MARK: - Q-006 同じ文字列を3つの処理に与える

    func testQ006_SameStringInEachProcess() throws {
        XCTAssertEqual(try NumericQuantity.normalizedInput("7.50"), "7.5")
        assertError(.notNormalized, "7.50") { try NumericQuantity.validatedIngredientAmount($0) }
        assertError(.notNormalized, "7.50") { try NumericQuantity.validatedShoppingListAmount($0) }

        assertError(.exceedsMaximum, "100000") { try NumericQuantity.normalizedInput($0) }
        assertError(.exceedsMaximum, "100000") { try NumericQuantity.validatedIngredientAmount($0) }
        XCTAssertEqual(try NumericQuantity.validatedShoppingListAmount("100000"), 100000)
    }

    // MARK: - Q-007 材料の保存値の文字数

    func testQ007_IngredientAmountLength() throws {
        XCTAssertEqual(try NumericQuantity.validatedIngredientAmount(Self.twentyCharacters).description, Self.twentyCharacters)
        // 21文字以上は、Decimalへの変換の前に文字数の確認で拒否される（notRepresentable ではない）
        assertError(.tooLong, Self.twentyOneCharacters) { try NumericQuantity.validatedIngredientAmount($0) }
        assertError(.tooLong, Self.fortyOneDigits) { try NumericQuantity.validatedIngredientAmount($0) }
    }
}
