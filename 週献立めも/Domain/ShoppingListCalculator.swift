//
//  ShoppingListCalculator.swift
//  週献立めも
//
//  買い物リストの計算（data-design 3.2「計算」・3.4「集約手順」、2章の固定キー）
//  データベースとUIに依存しない。保存されている全データ（AppData）から、1つの週の項目を計算する。
//  数値数量は Decimal で計算し、途中で丸めない（表示の丸めは QuantityDisplay）。
//  合算は、曜日（月→日）、料理の表示順、材料の表示順の固定の順序で行う。
//

import Foundation

enum ShoppingListCalculationError: Error, Equatable {
    case recipeNotFound(recipeID: String)                                 // 料理のレシピがない（外部キーがあるため通常は起こらない）
    case invalidIngredientAmount(recipeID: String, ingredientID: String)  // 保存されている材料の数量が不正（data-design 3.1）
    case invalidIngredient(recipeID: String, ingredientID: String)        // 数量の種別・単位・文字数量の組み合わせが不正
    case invalidServings(dishID: String)                                  // 人数・基準人数が範囲外（DBの制約があるため通常は起こらない）
    case resultNotRepresentable                                           // 合算結果を正規化済み10進文字列にできない
}

// 既知単位の換算（data-design 3.4 手順4）。定義済みの表記（前後空白除去済み）との完全一致だけを換算する
enum UnitConversion {
    private static let table: [String: (unit: String, factor: Decimal)] = [
        "g": ("g", 1), "ｇ": ("g", 1), "kg": ("g", 1000), "ｋｇ": ("g", 1000),
        "ml": ("ml", 1), "mL": ("ml", 1), "ｍｌ": ("ml", 1), "ｍＬ": ("ml", 1),
        "L": ("ml", 1000), "l": ("ml", 1000), "Ｌ": ("ml", 1000), "ｌ": ("ml", 1000),
        "cc": ("ml", 1), "ｃｃ": ("ml", 1),
    ]

    // 換算後の単位と倍率。換算の対象でなければ、単位をそのまま倍率1で返す
    static func convert(_ unit: String) -> (unit: String, factor: Decimal) {
        table[unit] ?? (unit, 1)
    }
}

enum ShoppingListCalculator {

    // 1つの週の項目を、最初に現れた順に返す。調味料辞書に完全一致する材料は除外する。
    // aggregationName は表記ゆれ対応表（テストではテスト用の対応表を渡す。test-design S-016）
    static func calculate(weekKey: String, data: AppData,
                          aggregationName: (String) -> String = IngredientNameMapping.aggregationName(for:)) throws -> [ShoppingListItemRecord] {
        let seasonings = Set(data.seasonings.map(\.name))
        let dishes = (data.plan(weekKey: weekKey)?.dishes ?? [])
            .sorted { ($0.weekday, $0.displayOrder, $0.id) < ($1.weekday, $1.displayOrder, $1.id) }

        var order: [String] = []
        var numericTotals: [String: (name: String, unit: String, total: Decimal)] = [:]
        var texts: [String: (name: String, text: String)] = [:]

        for dish in dishes {
            guard let recipe = data.recipe(id: dish.recipeID) else {
                throw ShoppingListCalculationError.recipeNotFound(recipeID: dish.recipeID)
            }
            guard (1...99).contains(dish.servings), (1...99).contains(recipe.baselineServings) else {
                throw ShoppingListCalculationError.invalidServings(dishID: dish.id)
            }
            let ingredients = recipe.ingredients.sorted { ($0.displayOrder, $0.id) < ($1.displayOrder, $1.id) }
            for ingredient in ingredients {
                // 手順2：元の材料名と調味料名の完全一致で除外する（集約名では判定しない）
                if seasonings.contains(ingredient.ingredientName) { continue }
                // 手順3：表記ゆれ対応表で集約名を決める
                let name = aggregationName(ingredient.ingredientName)
                switch ingredient.quantityType {
                case "numeric":
                    guard let stored = ingredient.numericAmount, let unit = ingredient.unit, !unit.isEmpty else {
                        throw ShoppingListCalculationError.invalidIngredient(recipeID: recipe.id, ingredientID: ingredient.id)
                    }
                    let amount: Decimal
                    do {
                        amount = try NumericQuantity.validatedIngredientAmount(stored)
                    } catch {
                        throw ShoppingListCalculationError.invalidIngredientAmount(recipeID: recipe.id, ingredientID: ingredient.id)
                    }
                    // 手順1：材料数量 × 献立人数 ÷ 基準人数（乗算のあとに除算）。手順4：既知単位の換算
                    let conversion = UnitConversion.convert(unit)
                    let needed = amount * Decimal(dish.servings) / Decimal(recipe.baselineServings) * conversion.factor
                    let key = itemKey(weekKey: weekKey, aggregationName: name, quantityType: "numeric", discriminator: conversion.unit)
                    if let current = numericTotals[key] {
                        numericTotals[key] = (name, conversion.unit, current.total + needed)
                    } else {
                        numericTotals[key] = (name, conversion.unit, needed)
                        order.append(key)
                    }
                case "text":
                    // 文字数量は倍率計算せず、同じ集約名・同じ文字数量を1項目にまとめる
                    guard let text = ingredient.textAmount, !text.isEmpty else {
                        throw ShoppingListCalculationError.invalidIngredient(recipeID: recipe.id, ingredientID: ingredient.id)
                    }
                    let key = itemKey(weekKey: weekKey, aggregationName: name, quantityType: "text", discriminator: text)
                    if texts[key] == nil {
                        texts[key] = (name, text)
                        order.append(key)
                    }
                default:
                    throw ShoppingListCalculationError.invalidIngredient(recipeID: recipe.id, ingredientID: ingredient.id)
                }
            }
        }

        return try order.map { key in
            if let numeric = numericTotals[key] {
                guard let quantity = try? NumericQuantity.normalizedString(numeric.total) else {
                    throw ShoppingListCalculationError.resultNotRepresentable
                }
                return ShoppingListItemRecord(itemKey: key, aggregationName: numeric.name, quantityType: "numeric",
                                              numericQuantity: quantity, unit: numeric.unit, textQuantity: nil)
            }
            let text = texts[key]!
            return ShoppingListItemRecord(itemKey: key, aggregationName: text.name, quantityType: "text",
                                          numericQuantity: nil, unit: nil, textQuantity: text.text)
        }
    }

    // 固定キー：weekKey + 集約名 + 数量種別 + （数値数量：換算後の単位／文字数量：文字数量の文字列）。数量は含めない。
    // 各部分の前に文字数を付けてつなぎ、区切りの文字が名前に含まれていても別のキーと重ならないようにする
    static func itemKey(weekKey: String, aggregationName: String, quantityType: String, discriminator: String) -> String {
        [weekKey, aggregationName, quantityType, discriminator].map { "\($0.count):\($0)" }.joined()
    }
}
