//
//  WeeklyMenuView.swift
//  週献立めも
//
//  S-01 週間献立（screen-design §2）
//  対象週、前週／翌週、曜日ごとの料理（料理名と人数）、料理の追加・削除、人数の変更、レシピのボタン（常設）。
//  料理の追加は S-02 を選択モードで開き、選んだレシピを当該曜日に追加して S-01 へ戻る。
//

import SwiftUI

@MainActor
struct WeeklyMenuView: View {
    let model: AppModel

    enum Route: Hashable {
        case recipes                    // S-02 管理モード
        case selectRecipe(weekday: Int) // S-02 選択モード
        case shoppingList               // S-04
        case settings                   // S-05
    }

    @State private var path: [Route] = []
    @State private var servingsTarget: PlannedDishRecord?
    @State private var showsCopy = false
    @State private var failureMessage: String?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                weekHeader
                guidance
                ForEach(1...7, id: \.self) { weekday in
                    daySection(weekday)
                }
            }
            .navigationTitle("週間献立")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink(value: Route.settings) {
                        Label("設定", systemImage: "gearshape")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // レシピの有無や献立の有無にかかわらず常に表示する
                    NavigationLink("レシピ", value: Route.recipes)
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .recipes:
                    RecipeListView(model: model, mode: .manage)
                case let .selectRecipe(weekday):
                    RecipeListView(model: model, mode: .select(onSelect: { recipe in
                        path.removeLast()
                        Task { await add(recipe, weekday: weekday) }
                    }))
                case .shoppingList:
                    ShoppingListView(model: model)
                case .settings:
                    SettingsView(model: model)
                }
            }
            .sheet(isPresented: $showsCopy) {
                WeekCopyView(model: model)
            }
            .sheet(item: $servingsTarget) { dish in
                ServingsEditView(model: model, dish: dish, recipeName: model.data.recipe(id: dish.recipeID)?.name ?? "")
            }
            .alert("保存できませんでした", isPresented: Binding(get: { failureMessage != nil }, set: { if !$0 { failureMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failureMessage ?? "")
            }
        }
    }

    // 対象週と、前週・翌週への移動
    private var weekHeader: some View {
        Section {
            VStack(spacing: 8) {
                Text(WeekCalendar.weekLabel(weekKey: model.selectedWeekKey))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                HStack {
                    Button { model.showWeek(offsetBy: -1) } label: { Label("前週", systemImage: "chevron.left") }
                    Spacer()
                    if model.selectedWeekKey != WeekCalendar.weekKey(containing: Date()) {
                        Button("今週") { model.showCurrentWeek() }
                        Spacer()
                    }
                    Button { model.showWeek(offsetBy: 1) } label: {
                        HStack(spacing: 4) { Text("翌週"); Image(systemName: "chevron.right") }
                    }
                }
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 4)
            NavigationLink(value: Route.shoppingList) {
                Label(shoppingListTitle, systemImage: "cart")
            }
            Button {
                showsCopy = true
            } label: {
                Label("他の週の献立をコピー", systemImage: "doc.on.doc")
            }
        }
    }

    // 再計算が必要な状態（古い可能性）は、S-01 からも分かるようにする
    private var shoppingListTitle: String {
        model.data.shoppingList(weekKey: model.selectedWeekKey)?.needsRecalculation == true ? "買い物リスト（更新が必要）" : "買い物リスト"
    }

    // 空状態の案内（screen-design §2「空状態」）
    @ViewBuilder
    private var guidance: some View {
        if model.recipes.isEmpty {
            Section {
                Text("レシピがまだありません。右上の「レシピ」からレシピの一覧を開いてください。")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        } else if model.data.plan(weekKey: model.selectedWeekKey)?.dishes.isEmpty ?? true {
            Section {
                Text("この週の献立はまだありません。各曜日の「料理を追加」から料理を追加してください。")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func daySection(_ weekday: Int) -> some View {
        Section(WeekCalendar.dayLabel(weekKey: model.selectedWeekKey, weekday: weekday)) {
            ForEach(model.dishes(weekKey: model.selectedWeekKey, weekday: weekday), id: \.id) { dish in
                Button {
                    servingsTarget = dish
                } label: {
                    HStack {
                        Text(model.data.recipe(id: dish.recipeID)?.name ?? "（レシピが見つかりません）")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(dish.servings)人分")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityHint("人数を変更します")
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("献立から削除", role: .destructive) {
                        Task { await remove(dish) }
                    }
                }
            }
            NavigationLink(value: Route.selectRecipe(weekday: weekday)) {
                Label("料理を追加", systemImage: "plus")
            }
        }
    }

    private func add(_ recipe: RecipeRecord, weekday: Int) async {
        failureMessage = SaveMessages.failure(for: await model.addDish(recipe: recipe, weekday: weekday))
    }

    private func remove(_ dish: PlannedDishRecord) async {
        failureMessage = SaveMessages.failure(for: await model.removeDish(id: dish.id))
    }
}

extension PlannedDishRecord: Identifiable {}
