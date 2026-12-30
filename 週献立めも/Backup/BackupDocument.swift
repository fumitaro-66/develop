//
//  BackupDocument.swift
//  週献立めも
//
//  バックアップJSONの形式と、書き出し・復元前の検証（data-design 6章、technical-design 7章）
//  数値数量は JSON の文字列型で、正規化済み10進文字列として書き出す。表記ゆれ対応表、買い物リストの項目そのものと
//  needsRecalculation は含めない（復元時に再計算する）。
//  復元前の検証は、ファイルの内容をメモリ上で読み、形式・版・ID重複・関連付け・値の範囲を確かめる。データベースには触れない。
//

import Foundation

struct BackupDocument: Codable, Equatable {
    static let currentFormatVersion = 1

    struct Recipe: Codable, Equatable {
        let id: String
        let name: String
        let baselineServings: Int
        let referenceURL: String?
        let notes: String?
    }

    struct Ingredient: Codable, Equatable {
        let id: String
        let recipeID: String
        let ingredientName: String
        let quantityType: String
        let numericAmount: String?
        let unit: String?
        let textAmount: String?
        let displayOrder: Int
    }

    struct Plan: Codable, Equatable {
        let id: String
        let weekKey: String
    }

    struct Dish: Codable, Equatable {
        let id: String
        let planID: String
        let recipeID: String
        let weekday: Int
        let servings: Int
        let displayOrder: Int
    }

    struct Seasoning: Codable, Equatable {
        let id: String
        let seasoningName: String
        let sourceType: String
    }

    // 購入済み・手動削除の状態。quantity は状態を付けた時点の数量（同じ固定キーの項目の保存済み数量）
    struct ItemState: Codable, Equatable {
        let weekKey: String
        let itemKey: String
        let quantityType: String
        let quantity: String
        let manuallyRemoved: Bool
        let purchased: Bool
    }

    let formatVersion: Int
    let exportedAt: String
    let recipes: [Recipe]
    let recipeIngredients: [Ingredient]
    let weeklyPlans: [Plan]
    let plannedDishes: [Dish]
    let seasoningDictionary: [Seasoning]
    let shoppingListStates: [ItemState]
}

// バックアップの作成の失敗
enum BackupExportError: Error, Equatable {
    case invalidShoppingListQuantity(weekKey: String)              // 保存されている買い物リストの数量が不正
    case invalidIngredientAmount(recipeName: String)               // 保存されている材料の数量が不正（実装で決めた扱い）
    case encodingFailed
}

// 復元前の検証の失敗。画面では種類ごとに説明する
enum BackupValidationError: Error, Equatable {
    case notBackupFile                       // JSONとして読めない、またはバックアップの形式ではない
    case unsupportedVersion(Int)             // 対応していない版
    case invalidValue(String)                // 値が不正（必須の項目、範囲、形式）
    case duplicateID(String)                 // IDの重複
    case brokenReference(String)             // 参照先がない（関連付けの不整合）
}

enum BackupCodec {

    // MARK: - 書き出し

    // 保存先から読んだ全データから、バックアップを作る。不正な値や推測した値は書き出さない
    static func makeDocument(from data: AppData, exportedAt: Date) throws -> BackupDocument {
        for recipe in data.recipes {
            for ingredient in recipe.ingredients where ingredient.quantityType == "numeric" {
                guard let amount = ingredient.numericAmount, (try? NumericQuantity.validatedIngredientAmount(amount)) != nil else {
                    throw BackupExportError.invalidIngredientAmount(recipeName: recipe.name)
                }
            }
        }
        var states: [BackupDocument.ItemState] = []
        for list in data.shoppingLists {
            for entry in list.entries {
                let item = entry.item
                let quantity: String
                switch item.quantityType {
                case "numeric":
                    guard let stored = item.numericQuantity, (try? NumericQuantity.validatedShoppingListAmount(stored)) != nil else {
                        throw BackupExportError.invalidShoppingListQuantity(weekKey: list.weekKey)
                    }
                    quantity = stored
                default:
                    guard let text = item.textQuantity else { throw BackupExportError.invalidShoppingListQuantity(weekKey: list.weekKey) }
                    quantity = text
                }
                // 既定の状態（どちらも false）は、復元しても変わらないため書き出さない（実装で決めた扱い）
                if entry.manuallyRemoved || entry.purchased {
                    states.append(.init(weekKey: list.weekKey, itemKey: item.itemKey, quantityType: item.quantityType, quantity: quantity,
                                        manuallyRemoved: entry.manuallyRemoved, purchased: entry.purchased))
                }
            }
        }
        return BackupDocument(
            formatVersion: BackupDocument.currentFormatVersion,
            exportedAt: ISO8601DateFormatter().string(from: exportedAt),
            recipes: data.recipes.map { .init(id: $0.id, name: $0.name, baselineServings: $0.baselineServings,
                                              referenceURL: $0.referenceURL, notes: $0.notes) },
            recipeIngredients: data.recipes.flatMap { recipe in
                recipe.ingredients.map { .init(id: $0.id, recipeID: recipe.id, ingredientName: $0.ingredientName, quantityType: $0.quantityType,
                                               numericAmount: $0.numericAmount, unit: $0.unit, textAmount: $0.textAmount,
                                               displayOrder: $0.displayOrder) }
            },
            weeklyPlans: data.plans.map { .init(id: $0.id, weekKey: $0.weekKey) },
            plannedDishes: data.plans.flatMap { plan in
                plan.dishes.map { .init(id: $0.id, planID: plan.id, recipeID: $0.recipeID, weekday: $0.weekday,
                                        servings: $0.servings, displayOrder: $0.displayOrder) }
            },
            seasoningDictionary: data.seasonings.map { .init(id: $0.id, seasoningName: $0.name, sourceType: $0.sourceType) },
            shoppingListStates: states)
    }

    static func encode(_ document: BackupDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            return try encoder.encode(document)
        } catch {
            throw BackupExportError.encodingFailed
        }
    }

    // MARK: - 復元前の検証

    private struct VersionProbe: Decodable {
        let formatVersion: Int
    }

    // ファイルの内容を読み、検証に通ったバックアップを返す
    static func decodeAndValidate(_ data: Data) throws -> BackupDocument {
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(VersionProbe.self, from: data) else { throw BackupValidationError.notBackupFile }
        guard probe.formatVersion == BackupDocument.currentFormatVersion else {
            throw BackupValidationError.unsupportedVersion(probe.formatVersion)
        }
        let document: BackupDocument
        do {
            document = try decoder.decode(BackupDocument.self, from: data)
        } catch let DecodingError.typeMismatch(_, context), let DecodingError.valueNotFound(_, context) {
            throw BackupValidationError.invalidValue(path(context.codingPath))
        } catch let DecodingError.keyNotFound(key, context) {
            throw BackupValidationError.invalidValue(path(context.codingPath + [key]))
        } catch {
            throw BackupValidationError.notBackupFile
        }
        try validate(document)
        return document
    }

    static func validate(_ document: BackupDocument) throws {
        guard ISO8601DateFormatter().date(from: document.exportedAt) != nil else { throw BackupValidationError.invalidValue("exportedAt") }

        let recipeIDs = try uniqueIDs(document.recipes.map(\.id), "recipes")
        for recipe in document.recipes {
            try require(isTrimmedNonEmpty(recipe.name), "recipes.name")
            try require((1...99).contains(recipe.baselineServings), "recipes.baselineServings")
            if let url = recipe.referenceURL { try require(isAcceptableURL(url), "recipes.referenceURL") }
        }

        _ = try uniqueIDs(document.recipeIngredients.map(\.id), "recipeIngredients")
        for ingredient in document.recipeIngredients {
            guard recipeIDs.contains(ingredient.recipeID) else { throw BackupValidationError.brokenReference("recipeIngredients.recipeID") }
            try require(isTrimmedNonEmpty(ingredient.ingredientName), "recipeIngredients.ingredientName")
            try require(ingredient.displayOrder >= 0, "recipeIngredients.displayOrder")
            switch ingredient.quantityType {
            case "numeric":
                // data-design 3.1 の手順3〜7。正規化済みでない値（例："7.50"）は不正として拒否する
                guard let amount = ingredient.numericAmount, (try? NumericQuantity.validatedIngredientAmount(amount)) != nil else {
                    throw BackupValidationError.invalidValue("recipeIngredients.numericAmount")
                }
                try require(ingredient.unit.map(isTrimmedNonEmpty) ?? false, "recipeIngredients.unit")
                try require(ingredient.textAmount == nil, "recipeIngredients.textAmount")
            case "text":
                try require(ingredient.textAmount.map(isTrimmedNonEmpty) ?? false, "recipeIngredients.textAmount")
                try require(ingredient.numericAmount == nil && ingredient.unit == nil, "recipeIngredients.numericAmount")
            default:
                throw BackupValidationError.invalidValue("recipeIngredients.quantityType")
            }
        }

        let planIDs = try uniqueIDs(document.weeklyPlans.map(\.id), "weeklyPlans")
        var weekKeys: Set<String> = []
        for plan in document.weeklyPlans {
            try require(WeekCalendar.isValidWeekKey(plan.weekKey), "weeklyPlans.weekKey")
            guard weekKeys.insert(plan.weekKey).inserted else { throw BackupValidationError.duplicateID("weeklyPlans.weekKey") }
        }

        _ = try uniqueIDs(document.plannedDishes.map(\.id), "plannedDishes")
        for dish in document.plannedDishes {
            guard planIDs.contains(dish.planID) else { throw BackupValidationError.brokenReference("plannedDishes.planID") }
            guard recipeIDs.contains(dish.recipeID) else { throw BackupValidationError.brokenReference("plannedDishes.recipeID") }
            try require((1...7).contains(dish.weekday), "plannedDishes.weekday")
            try require((1...99).contains(dish.servings), "plannedDishes.servings")
            try require(dish.displayOrder >= 0, "plannedDishes.displayOrder")
        }

        _ = try uniqueIDs(document.seasoningDictionary.map(\.id), "seasoningDictionary")
        var names: Set<String> = []
        for seasoning in document.seasoningDictionary {
            try require(isTrimmedNonEmpty(seasoning.seasoningName), "seasoningDictionary.seasoningName")
            try require(["initial", "user"].contains(seasoning.sourceType), "seasoningDictionary.sourceType")
            guard names.insert(seasoning.seasoningName).inserted else { throw BackupValidationError.duplicateID("seasoningDictionary.seasoningName") }
        }

        var stateKeys: Set<String> = []
        for state in document.shoppingListStates {
            try require(WeekCalendar.isValidWeekKey(state.weekKey), "shoppingListStates.weekKey")
            try require(!state.itemKey.isEmpty, "shoppingListStates.itemKey")
            switch state.quantityType {
            case "numeric":
                // 買い物リストの保存済み数量と同じ規則（20文字・99999の上限は適用しない）
                try require((try? NumericQuantity.validatedShoppingListAmount(state.quantity)) != nil, "shoppingListStates.quantity")
            case "text":
                try require(isTrimmedNonEmpty(state.quantity), "shoppingListStates.quantity")
            default:
                throw BackupValidationError.invalidValue("shoppingListStates.quantityType")
            }
            guard stateKeys.insert("\(state.weekKey.count):\(state.weekKey)\(state.itemKey)").inserted else {
                throw BackupValidationError.duplicateID("shoppingListStates")
            }
        }
    }

    // MARK: - 補助

    // 誤りのあった項目の場所（例：recipeIngredients.0.numericAmount）
    private static func path(_ codingPath: [CodingKey]) -> String {
        codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
    }

    private static let spaces = CharacterSet(charactersIn: " \u{3000}")

    private static func isTrimmedNonEmpty(_ value: String) -> Bool {
        !value.isEmpty && value.trimmingCharacters(in: spaces) == value
    }

    private static func isAcceptableURL(_ string: String) -> Bool {
        guard isTrimmedNonEmpty(string), let components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return false }
        return true
    }

    private static func require(_ condition: Bool, _ field: String) throws {
        guard condition else { throw BackupValidationError.invalidValue(field) }
    }

    // IDが UUID の形式（36文字）で、重複していないこと
    private static func uniqueIDs(_ ids: [String], _ entity: String) throws -> Set<String> {
        var seen: Set<String> = []
        for id in ids {
            guard id.count == 36, UUID(uuidString: id) != nil else { throw BackupValidationError.invalidValue("\(entity).id") }
            guard seen.insert(id).inserted else { throw BackupValidationError.duplicateID("\(entity).id") }
        }
        return seen
    }
}
