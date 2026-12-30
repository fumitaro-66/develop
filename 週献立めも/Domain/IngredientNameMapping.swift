//
//  IngredientNameMapping.swift
//  週献立めも
//
//  材料名の表記ゆれ対応表（data-design 2章 IngredientNameMapping、3.4 手順3）
//  アプリ内の定数で、保存もバックアップもしない。ユーザーが編集する機能は初期版では設けない。
//  対応表にない名前は、元の材料名をそのまま集約名にする（完全一致で集約する）。
//  調味料の除外は元の材料名で判定するため（3.4 手順2）、この表は調味料の除外に影響しない。調味料名はこの表に入れない。
//  初期の内容は実装時の案（2026-12-31）で、ユーザーの確認を受ける。
//

import Foundation

enum IngredientNameMapping {

    // 集約名 → その集約名にまとめる表記（集約名そのものは書かなくてよい）
    private static let groups: [(name: String, variants: [String])] = [
        ("玉ねぎ", ["玉葱", "たまねぎ", "タマネギ"]),
        ("にんじん", ["人参", "ニンジン"]),
        ("じゃがいも", ["じゃが芋", "ジャガイモ", "馬鈴薯"]),
        ("ねぎ", ["葱", "ネギ"]),
        ("長ねぎ", ["長葱", "長ネギ"]),
        ("しょうが", ["生姜", "ショウガ"]),
        ("にんにく", ["大蒜", "ニンニク"]),
        ("きゅうり", ["胡瓜", "キュウリ"]),
        ("なす", ["茄子", "ナス"]),
        ("かぼちゃ", ["南瓜", "カボチャ"]),
        ("ごぼう", ["牛蒡", "ゴボウ"]),
        ("大根", ["だいこん", "ダイコン"]),
        ("しいたけ", ["椎茸", "シイタケ"]),
        ("ほうれん草", ["ほうれんそう", "ホウレンソウ"]),
        ("もやし", ["モヤシ"]),
        ("卵", ["玉子", "たまご", "タマゴ"]),
    ]

    static let table: [String: String] = {
        var table: [String: String] = [:]
        for group in groups {
            table[group.name] = group.name
            for variant in group.variants { table[variant] = group.name }
        }
        return table
    }()

    // 集約名。対応表にない名前は、そのまま返す
    static func aggregationName(for ingredientName: String) -> String {
        table[ingredientName] ?? ingredientName
    }
}
