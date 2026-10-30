//
//  RecipeInputValidation.swift
//  週献立めも
//
//  レシピの入力の検証（data-design 3.1「人数の入力」「レシピの入力の検証」、test-design V-001〜V-008）
//  画面の入力（文字列）から、RecipeStore に渡す検証済みの値（RecipeRecord）を作る。データベースには触れない。
//  現在の入力値が通常の入力規則を満たすかだけを確かめ、保存値が不正な材料を修正したかどうか（R-023）は扱わない。
//

import Foundation

// 材料行の入力（画面の入力のまま）
struct RecipeIngredientInput: Equatable {
    let id: String                 // 既存の材料は元のID、新しい材料は画面が作ったID
    let ingredientName: String
    let quantityType: String       // "numeric" または "text"（RecipeIngredientRecord と同じ）
    let amount: String             // 数値数量、または文字数量
    let unit: String
}

// レシピの入力（画面の入力のまま）
struct RecipeInput: Equatable {
    let id: String
    let name: String
    let baselineServings: String
    let referenceURL: String
    let notes: String
    let ingredients: [RecipeIngredientInput]
}

// 入力の誤り。index は材料行の番号（入力の行の順、0から）
enum RecipeInputError: Equatable {
    case nameEmpty
    case servingsInvalid
    case referenceURLInvalid
    case ingredientNameEmpty(index: Int)
    case quantityTypeInvalid(index: Int, value: String)
    case numericAmount(index: Int, NumericQuantityError)
    case unitEmpty(index: Int)
    case textAmountEmpty(index: Int)
}

// 見つかったすべての誤り（レシピ名、基準人数、参考URL、材料（行の順。行の中では材料名、数量種別、数量、単位）の順）
struct RecipeValidationFailure: Error, Equatable {
    let errors: [RecipeInputError]
}

// 人数の入力の誤り
enum ServingsInputError: Error, Equatable {
    case invalid
}

enum RecipeInputValidation {

    // 入力を検証し、検証済みの値を返す。誤りが1つでもあれば、すべての誤りを RecipeValidationFailure で投げる
    static func validate(_ input: RecipeInput) throws -> RecipeRecord {
        var errors: [RecipeInputError] = []

        let name = trimmed(input.name)
        if name.isEmpty { errors.append(.nameEmpty) }

        let servings = try? normalizedServings(input.baselineServings)
        if servings == nil { errors.append(.servingsInvalid) }

        let referenceURL = trimmed(input.referenceURL)
        if !referenceURL.isEmpty && !isAcceptableURL(referenceURL) { errors.append(.referenceURLInvalid) }

        var ingredients: [RecipeIngredientRecord] = []
        for (index, row) in input.ingredients.enumerated() {
            if let ingredient = validatedIngredient(row, index: index, errors: &errors) {
                ingredients.append(ingredient)
            }
        }

        guard errors.isEmpty, let servings else { throw RecipeValidationFailure(errors: errors) }
        return RecipeRecord(id: input.id, name: name, baselineServings: servings,
                            referenceURL: referenceURL.isEmpty ? nil : referenceURL,
                            notes: input.notes.isEmpty ? nil : input.notes,
                            ingredients: ingredients)
    }

    // 人数の入力（基準人数・献立人数）：前後の空白を除去し、全角数字を半角にし、^[0-9]{1,2}$ に一致して1〜99であることを確かめる
    static func normalizedServings(_ input: String) throws -> Int {
        let converted = String(String.UnicodeScalarView(trimmed(input).unicodeScalars.map { scalar -> Unicode.Scalar in
            (0xFF10...0xFF19).contains(scalar.value) ? Unicode.Scalar(scalar.value - 0xFF10 + 0x30)! : scalar
        }))
        guard (1...2).contains(converted.count),
              converted.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }),
              let value = Int(converted), (1...99).contains(value) else {
            throw ServingsInputError.invalid
        }
        return value
    }

    // MARK: - 補助

    // 材料行を検証する。誤りは errors に加え、誤りがなければ検証済みの材料を返す。
    // 数量種別が誤っている行では、数量と単位の意味が決まらないため、数量と単位は確かめない
    private static func validatedIngredient(_ row: RecipeIngredientInput, index: Int, errors: inout [RecipeInputError]) -> RecipeIngredientRecord? {
        let errorCount = errors.count
        let name = trimmed(row.ingredientName)
        if name.isEmpty { errors.append(.ingredientNameEmpty(index: index)) }

        var numericAmount: String?
        var unit: String?
        var textAmount: String?
        switch row.quantityType {
        case "numeric":
            do {
                numericAmount = try NumericQuantity.normalizedInput(row.amount)
            } catch let error as NumericQuantityError {
                errors.append(.numericAmount(index: index, error))
            } catch {
                // normalizedInput は NumericQuantityError だけを投げる。それ以外のエラーは来ないが、誤りとして扱う
                errors.append(.numericAmount(index: index, .invalidFormat))
            }
            unit = trimmed(row.unit)
            if unit?.isEmpty == true { errors.append(.unitEmpty(index: index)) }
        case "text":
            textAmount = trimmed(row.amount)
            if textAmount?.isEmpty == true { errors.append(.textAmountEmpty(index: index)) }
        default:
            errors.append(.quantityTypeInvalid(index: index, value: row.quantityType))
        }

        guard errors.count == errorCount else { return nil }
        return RecipeIngredientRecord(id: row.id, ingredientName: name, quantityType: row.quantityType,
                                      numericAmount: numericAmount, unit: unit, textAmount: textAmount, displayOrder: index)
    }

    // 前後の半角スペースと全角空白だけを除去する（タブや改行は除去しない）
    private static let spaces = CharacterSet(charactersIn: " \u{3000}")

    private static func trimmed(_ string: String) -> String {
        string.trimmingCharacters(in: spaces)
    }

    // スキームが http または https（大文字・小文字を区別しない）で、ホストがあること
    private static func isAcceptableURL(_ string: String) -> Bool {
        guard let components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return false
        }
        return true
    }
}
