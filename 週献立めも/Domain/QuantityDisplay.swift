//
//  QuantityDisplay.swift
//  週献立めも
//
//  数量の表示（data-design 3.3「表示」）
//  最終的な合算結果を小数第2位に四捨五入し（NSDecimalRound、scale 2、.plain）、末尾の0と不要な小数点を省く。
//  正の値が丸めで0になる場合は「0.01未満」と表示する。桁区切りは使わない。内部の値は丸めない。
//

import Foundation

enum QuantityDisplay {

    static let belowMinimum = "0.01未満"

    static func text(_ value: Decimal) -> String {
        var source = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 2, .plain)
        if value > 0 && rounded == 0 { return belowMinimum }
        // 正の値は正規化済み10進文字列にする（末尾の0を省く）。それ以外は Decimal の文字列のまま
        return (try? NumericQuantity.normalizedString(rounded)) ?? rounded.description
    }

    // 買い物リストの項目の数量と単位（例：「1500g」「2個」「少々」）。保存値が不正なら nil（推測した数量を表示しない）
    static func itemText(_ item: ShoppingListItemRecord) -> String? {
        switch item.quantityType {
        case "numeric":
            guard let stored = item.numericQuantity, let unit = item.unit,
                  let value = try? NumericQuantity.validatedShoppingListAmount(stored) else { return nil }
            return text(value) + unit
        case "text":
            return item.textQuantity
        default:
            return nil
        }
    }
}
