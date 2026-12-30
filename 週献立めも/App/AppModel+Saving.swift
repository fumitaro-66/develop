//
//  AppModel+Saving.swift
//  週献立めも
//
//  画面からの保存の操作（technical-design 4.6「保存の流れと結果の判定」「⑦と再試行」）
//  どの保存も Database.save(changes:reload:) の1回の変更の処理（1つのトランザクション）で行い、
//  判定のあとは必ず保存先から全データを読み直して画面の状態を作り直す（AppDataStore.load）。
//  同じ変更を自動で再実行しない。再試行は、画面に残した入力でユーザーが行う。
//

import Foundation

// 画面に返す保存の結果
enum SaveStatus: Equatable {
    case committed      // 確定した
    case notCommitted   // 確定していない（入力を残したまま再試行してよい）
    case unknown        // 確定したかどうか分からない（書き込みを止めている）
}

extension AppModel {

    // MARK: - レシピ（第1段階）

    // 新しいレシピを登録する。新しいレシピはどの週の献立にも使われていないため、再計算しない
    func addRecipe(_ recipe: RecipeRecord) async -> SaveStatus {
        await save { try RecipeStore.addRecipe(recipe, in: $0) }
    }

    // レシピを更新する。基準人数か材料が変わっていれば、そのレシピを使う週に再計算の印が立つ（RecipeStore）。
    // 確定したら、印の立った週を再計算する
    func updateRecipe(_ recipe: RecipeRecord) async -> SaveStatus {
        await saveAndRecalculate { try RecipeStore.updateRecipe(recipe, in: $0) }
    }

    // レシピ、材料、全週のそのレシピの料理を削除する
    func deleteRecipe(id: String) async -> SaveStatus {
        await saveAndRecalculate { try RecipeStore.deleteRecipe(id: id, in: $0) }
    }

    // MARK: - 書き込みの停止からの再試行（⑦）

    // ユーザーの操作のたびに1回だけ行う。変更の処理は呼ばない（technical-design 4.6「⑦と再試行」）
    func retryStoppedWrites() async {
        guard let database else { return }
        guard let result = await database.retry(reload: AppDataStore.load) else {
            writeStopReason = nil
            return
        }
        if case let .loaded(loaded) = result.reload { apply(loaded) }
        writeStopReason = result.writeStopReason
    }

    // MARK: - 共通の処理

    // 1回の保存を行い、読み直した全データで画面の状態を作り直す
    func save(_ changes: @escaping (SQLiteConnection) throws -> Void) async -> SaveStatus {
        await saveReportingChangesError(changes).status
    }

    // 保存を行い、確定したら再計算の印が立っている週を再計算する（data-design 4章）
    func saveAndRecalculate(_ changes: @escaping (SQLiteConnection) throws -> Void) async -> SaveStatus {
        let status = await save(changes)
        if status == .committed { await recalculatePendingWeeks() }
        return status
    }

    // 保存の結果と、変更の処理が投げたエラー（あれば）を返す。
    // 変更の処理のエラーは、計算の失敗とデータベースの失敗を区別するために使う
    func saveReportingChangesError(_ changes: @escaping (SQLiteConnection) throws -> Void) async -> (status: SaveStatus, changesError: Error?) {
        guard let database else { return (.notCommitted, nil) }
        let recorder = ChangesErrorRecorder()
        let result = await database.save(changes: { connection in
            do {
                try changes(connection)
            } catch {
                recorder.error = error
                throw error
            }
        }, reload: AppDataStore.load)
        if case let .loaded(loaded) = result.reload { apply(loaded) }
        writeStopReason = result.writeStopReason
        switch result.outcome {
        case .committed: return (.committed, recorder.error)
        case .notCommitted: return (.notCommitted, recorder.error)
        case .unknown: return (.unknown, recorder.error)
        }
    }

    // 再計算は第3段階で加える（AppModel+Recalculation.swift）
}

// 変更の処理の中で投げたエラーを、保存のあとに取り出すための入れ物
final class ChangesErrorRecorder {
    var error: Error?
}
