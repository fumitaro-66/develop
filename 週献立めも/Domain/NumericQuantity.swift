//
//  NumericQuantity.swift
//  週献立めも
//
//  数値数量の入力の正規化と保存値の検証（data-design 3.1）
//  SwiftData・SwiftUIに依存しない。数量の文字列だけを扱い、数量以外の整合性は確認しない。
//

import Foundation

// 数値数量の検証で違反した条件（data-design 3.1の手順）
enum NumericQuantityError: Error, Equatable {
    case tooLong            // 手順3：20文字を超える
    case invalidFormat      // 手順4：形式 ^[0-9]+(\.[0-9]+)?$ に一致しない（空欄を含む）
    case notNormalized      // 手順5：保存値が正規化済み10進文字列ではない
    case notRepresentable   // 手順6：Decimalへ変換できない、または文字列に戻すと一致しない
    case notPositive        // 手順7ほか：0より大きくない
    case exceedsMaximum     // 手順7：99999を超える
}

enum NumericQuantity {

    static let maxLength = 20
    static let maximum: Decimal = 99999

    private static let posix = Locale(identifier: "en_US_POSIX")

    // MARK: - 入力の正規化（手順1〜7）

    // ユーザーの入力を正規化済み10進文字列にする。保存する値は戻り値（手順8）。
    static func normalizedInput(_ input: String) throws -> String {
        let converted = convertFullWidth(input.trimmingCharacters(in: spaces))
        guard converted.count <= maxLength else { throw NumericQuantityError.tooLong }
        guard isPlainDecimal(converted) else { throw NumericQuantityError.invalidFormat }
        let normalized = normalize(converted)
        try checkIngredientRange(decimal(fromNormalized: normalized))
        return normalized
    }

    // MARK: - 保存値の検証（補正しない）

    // 材料の保存値（RecipeIngredient.numericAmount）。手順3〜7を確認する。
    static func validatedIngredientAmount(_ stored: String) throws -> Decimal {
        guard stored.count <= maxLength else { throw NumericQuantityError.tooLong }
        let value = try validatedNormalizedDecimal(stored)
        try checkIngredientRange(value)
        return value
    }

    // 買い物リストの保存値（合算後の数量）。手順4〜6と、0より大きいことを確認する。
    // 合算結果は20文字・99999を超えることがあるため、その上限は適用しない。
    static func validatedShoppingListAmount(_ stored: String) throws -> Decimal {
        let value = try validatedNormalizedDecimal(stored)
        guard value > 0 else { throw NumericQuantityError.notPositive }
        return value
    }

    // MARK: - 計算結果の保存形式

    // 再計算した合算結果（Decimal）を、買い物リストに保存する正規化済み10進文字列にする（data-design 2章・6章）。
    // 文字列にしたものが買い物リストの保存値の検証に通らない場合（0以下、Decimalで表せないなど）はエラーにする
    static func normalizedString(_ value: Decimal) throws -> String {
        let text = value.description
        guard isPlainDecimal(text) else { throw NumericQuantityError.notRepresentable }
        let normalized = normalize(text)
        _ = try validatedShoppingListAmount(normalized)
        return normalized
    }

    // MARK: - 手順ごとの処理

    // 手順1で除去する前後の半角・全角空白
    private static let spaces = CharacterSet(charactersIn: " \u{3000}")

    // 手順2：全角数字と全角小数点だけを半角にする
    private static func convertFullWidth(_ string: String) -> String {
        String(String.UnicodeScalarView(string.unicodeScalars.map { (scalar) -> Unicode.Scalar in
            switch scalar.value {
            case 0xFF10...0xFF19: return Unicode.Scalar(scalar.value - 0xFF10 + 0x30)!
            case 0xFF0E: return "."
            default: return scalar
            }
        }))
    }

    // 手順4：^[0-9]+(\.[0-9]+)?$ と同じ判定
    private static func isPlainDecimal(_ string: String) -> Bool {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
        }
    }

    // 手順5：整数部の先頭の0と、小数部の末尾の0を除去する（形式の確認後に呼ぶ）
    private static func normalize(_ plain: String) -> String {
        let parts = plain.split(separator: ".", omittingEmptySubsequences: false)
        let integer = parts[0].drop(while: { $0 == "0" })
        let fraction = parts.count == 2 ? String(parts[1].reversed().drop(while: { $0 == "0" }).reversed()) : ""
        let integerPart = integer.isEmpty ? "0" : String(integer)
        return fraction.isEmpty ? integerPart : integerPart + "." + fraction
    }

    // 手順4〜6：保存値が正規化済みで、Decimalで正確に表せることを確認する
    private static func validatedNormalizedDecimal(_ stored: String) throws -> Decimal {
        guard isPlainDecimal(stored) else { throw NumericQuantityError.invalidFormat }
        guard normalize(stored) == stored else { throw NumericQuantityError.notNormalized }
        return try decimal(fromNormalized: stored)
    }

    // 手順6：Decimalへ変換し、文字列に戻して一致することを確認する
    private static func decimal(fromNormalized normalized: String) throws -> Decimal {
        guard let value = Decimal(string: normalized, locale: posix) else {
            throw NumericQuantityError.notRepresentable
        }
        let restored = value.description
        guard isPlainDecimal(restored), normalize(restored) == normalized else {
            throw NumericQuantityError.notRepresentable
        }
        return value
    }

    // 手順7：0より大きく99999以下
    private static func checkIngredientRange(_ value: Decimal) throws {
        guard value > 0 else { throw NumericQuantityError.notPositive }
        guard value <= maximum else { throw NumericQuantityError.exceedsMaximum }
    }
}
