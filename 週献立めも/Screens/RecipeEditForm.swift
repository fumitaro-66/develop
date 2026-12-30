//
//  RecipeEditForm.swift
//  週献立めも
//
//  S-03 レシピ登録・編集の入力の状態（screen-design §4）
//  画面の入力（文字列）を持ち、保存の前に RecipeInputValidation で検証する。
//  保存値が不正な材料をユーザーが修正したかどうか（R-023）は、この画面側の状態で管理し、入力の検証には持ち込まない（data-design 3.1）。
//

import Foundation

struct RecipeEditForm: Equatable {

    struct Row: Equatable, Identifiable {
        let id: String                  // 既存の材料は元のID、新しい材料は画面が作ったID
        var ingredientName: String
        var quantityType: String        // "numeric" または "text"
        var numericAmount: String       // 数値数量の欄（種別を切り替えても入力を残す）
        var unit: String
        var textAmount: String          // 文字数量の欄
        // 読み込み時に、保存されている数値数量が不正と判定された（data-design 3.1「保存値の再読み込み時の検証」）
        let storedAmountInvalid: Bool
        // 不正と判定された行で、ユーザーが数量を変えたか（変えるまでは保存しない。R-023）
        var amountEdited = false

        static func new() -> Row {
            Row(id: UUID().uuidString, ingredientName: "", quantityType: "numeric", numericAmount: "", unit: "", textAmount: "",
                storedAmountInvalid: false)
        }

        // 保存値が不正で、まだ修正されていない
        var hasUnfixedStoredAmount: Bool {
            storedAmountInvalid && !amountEdited && quantityType == "numeric"
        }
    }

    let recipeID: String
    let isNew: Bool
    var name: String
    var baselineServings: String
    var referenceURL: String
    var notes: String
    var rows: [Row]

    // 新しいレシピ
    init() {
        recipeID = UUID().uuidString
        isNew = true
        name = ""
        baselineServings = ""
        referenceURL = ""
        notes = ""
        rows = []
    }

    // 保存済みのレシピを開く。保存値はそのまま入力欄に入れ、補正しない
    init(recipe: RecipeRecord) {
        recipeID = recipe.id
        isNew = false
        name = recipe.name
        baselineServings = String(recipe.baselineServings)
        referenceURL = recipe.referenceURL ?? ""
        notes = recipe.notes ?? ""
        rows = recipe.ingredients.map { ingredient in
            let isNumeric = ingredient.quantityType == "numeric"
            let invalid = isNumeric && (ingredient.numericAmount.map { (try? NumericQuantity.validatedIngredientAmount($0)) == nil } ?? true)
            return Row(id: ingredient.id, ingredientName: ingredient.ingredientName, quantityType: ingredient.quantityType,
                       numericAmount: isNumeric ? (ingredient.numericAmount ?? "") : "",
                       unit: ingredient.unit ?? "",
                       textAmount: isNumeric ? "" : (ingredient.textAmount ?? ""),
                       storedAmountInvalid: invalid)
        }
    }

    // 検証に渡す入力（数量種別に合わせて数量の欄を選ぶ）
    var input: RecipeInput {
        RecipeInput(id: recipeID, name: name, baselineServings: baselineServings, referenceURL: referenceURL, notes: notes,
                    ingredients: rows.map { row in
                        RecipeIngredientInput(id: row.id, ingredientName: row.ingredientName, quantityType: row.quantityType,
                                              amount: row.quantityType == "numeric" ? row.numericAmount : row.textAmount,
                                              unit: row.unit)
                    })
    }

    // 数値数量の欄を変えたときに呼ぶ（保存値が不正な行の修正の印）
    mutating func setNumericAmount(_ value: String, rowID: String) {
        guard let index = rows.firstIndex(where: { $0.id == rowID }), rows[index].numericAmount != value else { return }
        rows[index].numericAmount = value
        rows[index].amountEdited = true
    }

    // 保存の前の検証の結果
    enum Validation: Equatable {
        case valid(RecipeRecord)
        case invalid(errors: [RecipeInputError], unfixedRows: [Int])
    }

    func validate() -> Validation {
        let unfixed = rows.indices.filter { rows[$0].hasUnfixedStoredAmount }
        do {
            let record = try RecipeInputValidation.validate(input)
            return unfixed.isEmpty ? .valid(record) : .invalid(errors: [], unfixedRows: unfixed)
        } catch let failure as RecipeValidationFailure {
            return .invalid(errors: failure.errors, unfixedRows: unfixed)
        } catch {
            return .invalid(errors: [], unfixedRows: unfixed)
        }
    }

    // MARK: - 画面に出す文

    static func message(for error: RecipeInputError) -> String {
        switch error {
        case .nameEmpty: return "レシピ名を入力してください。"
        case .servingsInvalid: return "基準人数は1〜99の整数で入力してください。"
        case .referenceURLInvalid: return "URLは http:// または https:// で始まる形式で入力してください。"
        case .ingredientNameEmpty: return "材料名を入力してください。"
        case .quantityTypeInvalid: return "数量の種類を選んでください。"
        case .numericAmount(_, .tooLong): return "数量は20文字以内で入力してください。"
        case .numericAmount: return "数量は0より大きく99999以下の数で入力してください（例：1.5）。"
        case .unitEmpty: return "単位を入力してください。"
        case .textAmountEmpty: return "数量を入力してください（例：少々）。"
        }
    }

    static let unfixedStoredAmountMessage = "保存されている数量が正しくありません。正しい数量を入力してください。"
}

extension RecipeInputError {
    // 材料の誤りの行の番号（レシピ全体の誤りは nil）
    var rowIndex: Int? {
        switch self {
        case .nameEmpty, .servingsInvalid, .referenceURLInvalid: return nil
        case let .ingredientNameEmpty(index), let .quantityTypeInvalid(index, _), let .numericAmount(index, _),
             let .unitEmpty(index), let .textAmountEmpty(index):
            return index
        }
    }
}
