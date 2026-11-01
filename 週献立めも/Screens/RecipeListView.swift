//
//  RecipeListView.swift
//  週献立めも
//
//  S-02 レシピ一覧（第3段階aは管理モードの一覧の表示だけ。screen-design §3）
//  追加ボタンとS-03への遷移は第3段階b、削除は第3段階c、選択モードは第2段階で加える。
//

import SwiftUI

struct RecipeListView: View {
    // AppModel で並べ替え済みのレシピ（レシピ名の昇順、同じ名前はIDの昇順）
    let recipes: [RecipeRecord]

    var body: some View {
        Group {
            if recipes.isEmpty {
                Text("レシピがまだありません。")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 行をタップしても何も起こらない（編集は第3段階b）
                List(recipes, id: \.id) { recipe in
                    HStack {
                        Text(recipe.name)
                        Spacer()
                        Text("\(recipe.baselineServings)人分")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("レシピ")
    }
}
