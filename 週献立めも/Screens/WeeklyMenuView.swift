//
//  WeeklyMenuView.swift
//  週献立めも
//
//  S-01 週間献立（第3段階aの最小の形。screen-design §2）
//  レシピのボタン（常設）と、レシピが0件のときの案内だけを持つ。対象週、料理の一覧と追加などは第2段階で加える。
//

import SwiftUI

struct WeeklyMenuView: View {
    // 起動時に読み込んだレシピ。画面の移動では読み直さない
    let recipes: [RecipeRecord]

    var body: some View {
        NavigationStack {
            Group {
                if recipes.isEmpty {
                    Text("レシピがまだありません。右上の「レシピ」からレシピの一覧を開いてください。")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                } else {
                    // レシピが1件以上あるときの本文（料理を追加するよう案内する）は第2段階で作る
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("週間献立")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink("レシピ") {
                        RecipeListView(recipes: recipes)
                    }
                }
            }
        }
    }
}
