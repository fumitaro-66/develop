//
//  SeasoningInputValidation.swift
//  週献立めも
//
//  調味料名の入力の検証（requirements 3.3、screen-design §6）
//  前後の半角・全角空白を除去する。除去後に空欄の名前と、既存と重複する名前は不可。
//  重複は完全一致で判定する（全角・半角の変換や大文字・小文字の同一視はしない）。
//

import Foundation

enum SeasoningInputError: Error, Equatable {
    case empty
    case duplicate
}

enum SeasoningInputValidation {

    private static let spaces = CharacterSet(charactersIn: " \u{3000}")

    static func validatedName(_ input: String, existing: [String]) throws -> String {
        let name = input.trimmingCharacters(in: spaces)
        guard !name.isEmpty else { throw SeasoningInputError.empty }
        guard !existing.contains(name) else { throw SeasoningInputError.duplicate }
        return name
    }
}
