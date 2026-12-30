//
//  RecipeListView.swift
//  週献立めも
//
//  S-02 レシピ一覧（screen-design §3）
//  管理モード：閲覧、追加、編集、削除。選択モード：献立へ追加するレシピの選択と追加（編集・削除は不可）。
//  選択モードで新しく登録したレシピは、献立へ自動で追加しない。
//

import SwiftUI

@MainActor
struct RecipeListView: View {
    enum Mode {
        case manage
        case select(onSelect: (RecipeRecord) -> Void)
    }

    let model: AppModel
    let mode: Mode

    // 開いているシート（新しいレシピ、または編集するレシピ）
    private struct EditTarget: Identifiable {
        let id: String
        let recipe: RecipeRecord?
    }

    @State private var editTarget: EditTarget?
    @State private var deleteTarget: RecipeRecord?
    @State private var deleteFailureMessage: String?

    private var isManaging: Bool {
        if case .manage = mode { return true }
        return false
    }

    var body: some View {
        // AppModel で並べ替え済みのレシピ（レシピ名の昇順、同じ名前はIDの昇順）
        let recipes = model.recipes
        Group {
            if recipes.isEmpty {
                VStack(spacing: 8) {
                    Text("レシピがまだありません。")
                    Text("右上の「追加」からレシピを登録できます。")
                }
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !isManaging {
                        Section {
                            Text("献立に追加するレシピを選んでください。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        ForEach(recipes, id: \.id) { recipe in
                            Button {
                                switch mode {
                                case .manage: editTarget = EditTarget(id: recipe.id, recipe: recipe)
                                case let .select(onSelect): onSelect(recipe)
                                }
                            } label: {
                                HStack {
                                    Text(recipe.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(recipe.baselineServings)人分")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if isManaging {
                                    Button("削除", role: .destructive) { deleteTarget = recipe }
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(isManaging ? "レシピ" : "レシピを選ぶ")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("追加") {
                    editTarget = EditTarget(id: "new", recipe: nil)
                }
            }
        }
        .sheet(item: $editTarget) { target in
            RecipeEditView(model: model, recipe: target.recipe)
        }
        .confirmationDialog(deleteTarget.map { "「\($0.name)」を削除しますか？" } ?? "",
                            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible,
                            presenting: deleteTarget) { recipe in
            Button("削除する", role: .destructive) {
                Task { await delete(recipe) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("レシピと材料、すべての週の献立に登録されているこの料理が削除されます。")
        }
        .alert("削除できませんでした", isPresented: Binding(get: { deleteFailureMessage != nil }, set: { if !$0 { deleteFailureMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteFailureMessage ?? "")
        }
    }

    private func delete(_ recipe: RecipeRecord) async {
        let status = await model.deleteRecipe(id: recipe.id)
        switch status {
        case .committed: break
        case .notCommitted: deleteFailureMessage = "削除できませんでした。データは変更されていません。もう一度お試しください。"
        case .unknown: deleteFailureMessage = SaveMessages.failure(for: .unknown)
        }
    }
}
