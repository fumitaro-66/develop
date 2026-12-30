//
//  ShoppingListView.swift
//  週献立めも
//
//  S-04 買い物リスト（screen-design §5）
//  表示だけでは再計算しない。材料ごとの見出しの下に、単位・文字数量ごとの項目を表示する。
//  購入済みのチェックと手動削除は状態だけを更新する。再計算が必要な状態（needs_recalculation）は古い可能性として表示し、再試行できる。
//

import SwiftUI

@MainActor
struct ShoppingListView: View {
    let model: AppModel

    @State private var failureMessage: String?
    @State private var isRecalculating = false

    // 材料（集約名）ごとの項目。最初に現れた順
    private struct Group: Identifiable {
        let name: String
        var entries: [ShoppingListEntry]
        var id: String { name }
    }

    var body: some View {
        let weekKey = model.selectedWeekKey
        let list = model.data.shoppingList(weekKey: weekKey)
        let hasDishes = !(model.data.plan(weekKey: weekKey)?.dishes.isEmpty ?? true)
        let visible = (list?.entries ?? []).filter { !$0.manuallyRemoved }
        List {
            Section {
                Text(WeekCalendar.weekLabel(weekKey: weekKey))
                    .font(.headline)
            }
            if list?.needsRecalculation == true {
                staleSection
            }
            if visible.isEmpty {
                Section {
                    Text(emptyMessage(list: list, hasDishes: hasDishes))
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(groups(visible)) { group in
                    Section(group.name) {
                        ForEach(group.entries, id: \.item.itemKey) { entry in
                            itemRow(entry, weekKey: weekKey)
                        }
                    }
                }
            }
        }
        .navigationTitle("買い物リスト")
        .alert("保存できませんでした", isPresented: Binding(get: { failureMessage != nil }, set: { if !$0 { failureMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failureMessage ?? "")
        }
    }

    // 再計算に失敗した（または未反映の）とき：古い可能性の表示と再試行
    private var staleSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label("このリストは古い可能性があります", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("献立やレシピの変更を、買い物リストに反映できませんでした。前回のリストを表示しています。")
                    .font(.footnote)
                Button {
                    Task {
                        isRecalculating = true
                        await model.recalculatePendingWeeks()
                        isRecalculating = false
                        if model.lastRecalculationFailed {
                            failureMessage = "買い物リストを作り直せませんでした。レシピの材料の数量を確認してから、もう一度お試しください。"
                        }
                    }
                } label: {
                    if isRecalculating { ProgressView() } else { Text("再試行") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRecalculating)
            }
            .padding(.vertical, 4)
        }
    }

    private func itemRow(_ entry: ShoppingListEntry, weekKey: String) -> some View {
        Button {
            Task {
                failureMessage = SaveMessages.failure(for: await model.setPurchased(!entry.purchased, weekKey: weekKey, itemKey: entry.item.itemKey))
            }
        } label: {
            HStack {
                Image(systemName: entry.purchased ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(entry.purchased ? Color.accentColor : Color.secondary)
                if let text = QuantityDisplay.itemText(entry.item) {
                    Text(text)
                        .strikethrough(entry.purchased)
                        .foregroundStyle(entry.purchased ? .secondary : .primary)
                } else {
                    Label("数量が正しくありません", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                }
                Spacer()
                if entry.purchased {
                    Text("購入済み").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel("\(entry.item.aggregationName) \(QuantityDisplay.itemText(entry.item) ?? "数量が正しくありません")")
        .accessibilityValue(entry.purchased ? "購入済み" : "未購入")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("リストから削除", role: .destructive) {
                Task {
                    failureMessage = SaveMessages.failure(for: await model.setManuallyRemoved(true, weekKey: weekKey, itemKey: entry.item.itemKey))
                }
            }
        }
    }

    private func groups(_ entries: [ShoppingListEntry]) -> [Group] {
        var groups: [Group] = []
        for entry in entries {
            if let index = groups.firstIndex(where: { $0.name == entry.item.aggregationName }) {
                groups[index].entries.append(entry)
            } else {
                groups.append(Group(name: entry.item.aggregationName, entries: [entry]))
            }
        }
        return groups
    }

    // 空のときの説明（requirements 5章：献立がない状態と、材料がないため空の状態を区別する）
    private func emptyMessage(list: ShoppingListWeekData?, hasDishes: Bool) -> String {
        if !hasDishes { return "この週の献立はまだありません。週間献立に料理を追加すると、必要な材料が表示されます。" }
        if let list, !list.entries.isEmpty { return "すべての項目をリストから削除しました。献立やレシピを変更すると、もう一度表示されます。" }
        return "買う材料はありません。献立の料理に材料が登録されていないか、材料がすべて調味料として除外されています。"
    }
}
