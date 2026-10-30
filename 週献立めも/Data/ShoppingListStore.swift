//
//  ShoppingListStore.swift
//  週献立めも
//
//  買い物リストの保存の処理（technical-design 4.6「接続の管理」の、エンティティごとの型）
//  計算済みの項目を受け取って保存するだけとし、計算、項目の値の検証、固定キーの作り方は行わない（data-design 5章、test-design DB-008）。
//  ここにある処理は、Database.save(changes:reload:) の変更の処理の中で呼び、1つのトランザクションで行う。
//

import Foundation

// 計算済みの項目（ドメインの型は第3段階で作る）
struct ShoppingListItemRecord: Equatable {
    let itemKey: String
    let aggregationName: String
    let quantityType: String       // "numeric" または "text"
    let numericQuantity: String?
    let unit: String?
    let textQuantity: String?
}

// 1つの週の再計算の結果（項目が0件の週も含む）
struct ShoppingListWeekRecord: Equatable {
    let weekKey: String
    let items: [ShoppingListItemRecord]
}

enum ShoppingListStoreError: Error, Equatable {
    case duplicateWeek(weekKey: String)                    // 1回の反映の中で同じ週を2回指定した
    case stateNotFound(weekKey: String, itemKey: String)   // 状態の更新で、更新した行がちょうど1行でない
}

enum ShoppingListStore {

    // 再計算の結果を、渡した週の順に反映する。週ごとに、週の行を needs_recalculation=0 にし（なければ作る）、
    // 状態と項目を削除してから、新しい項目と既定の状態を1つずつ作る。失敗したらエラーを投げる（取り消しは Database が行う）
    static func applyRecalculation(_ weeks: [ShoppingListWeekRecord], in connection: SQLiteConnection) throws {
        // 書き込む前に、同じ週が2回指定されていないかを確かめる
        var seen: Set<String> = []
        for week in weeks where !seen.insert(week.weekKey).inserted {
            throw ShoppingListStoreError.duplicateWeek(weekKey: week.weekKey)
        }
        for week in weeks {
            try setNeedsRecalculation(false, weekKey: week.weekKey, in: connection)
            try connection.execute("DELETE FROM shopping_list_item_state WHERE week_key = ?", binding: [week.weekKey])
            try connection.execute("DELETE FROM shopping_list_item WHERE week_key = ?", binding: [week.weekKey])
            for item in week.items {
                try connection.execute("""
                    INSERT INTO shopping_list_item (week_key, item_key, aggregation_name, quantity_type, numeric_quantity, unit, text_quantity)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, binding: [week.weekKey, item.itemKey, item.aggregationName, item.quantityType, item.numericQuantity, item.unit, item.textQuantity])
                try connection.execute("""
                    INSERT INTO shopping_list_item_state (week_key, item_key, manually_removed, purchased) VALUES (?, ?, 0, 0)
                    """, binding: [week.weekKey, item.itemKey])
            }
        }
    }

    // 計算そのものが失敗した週に、再計算が必要という印を立てる（週の行がなければ印だけの行を作る）。
    // 項目と状態は変えない。同じ週を複数回指定してもよい（結果は同じ）
    static func markNeedsRecalculation(weekKeys: [String], in connection: SQLiteConnection) throws {
        for weekKey in weekKeys {
            try setNeedsRecalculation(true, weekKey: weekKey, in: connection)
        }
    }

    static func setPurchased(_ value: Bool, weekKey: String, itemKey: String, in connection: SQLiteConnection) throws {
        try updateState(column: "purchased", value: value, weekKey: weekKey, itemKey: itemKey, in: connection)
    }

    static func setManuallyRemoved(_ value: Bool, weekKey: String, itemKey: String, in connection: SQLiteConnection) throws {
        try updateState(column: "manually_removed", value: value, weekKey: weekKey, itemKey: itemKey, in: connection)
    }

    // 週の行の needs_recalculation を更新し、行がなければ作る（INSERT OR REPLACE は使わない）
    private static func setNeedsRecalculation(_ value: Bool, weekKey: String, in connection: SQLiteConnection) throws {
        let flag = value ? "1" : "0"
        let updated = try connection.execute("UPDATE shopping_list_week SET needs_recalculation = ? WHERE week_key = ?", binding: [flag, weekKey])
        if updated == 0 {
            try connection.execute("INSERT INTO shopping_list_week (week_key, needs_recalculation) VALUES (?, ?)", binding: [weekKey, flag])
        }
    }

    // 状態の行を UPDATE する。更新した行がちょうど1行でなければエラーにする（column は呼び出し側で固定した列名だけ）
    private static func updateState(column: String, value: Bool, weekKey: String, itemKey: String, in connection: SQLiteConnection) throws {
        let updated = try connection.execute(
            "UPDATE shopping_list_item_state SET \(column) = ? WHERE week_key = ? AND item_key = ?",
            binding: [value ? "1" : "0", weekKey, itemKey])
        guard updated == 1 else { throw ShoppingListStoreError.stateNotFound(weekKey: weekKey, itemKey: itemKey) }
    }
}
