//
//  WeekCopyView.swift
//  週献立めも
//
//  週の献立のコピー（screen-design §2「週コピー」）
//  コピー先は表示中の週に固定し、ユーザーはコピー元の週だけを選ぶ（初期値は前週）。
//  コピー元に献立がない場合と、コピー元が表示中の週と同じ場合は実行できない。
//  コピー先に献立がある場合は置き換えの確認を表示し、承認したときだけ週全体を置き換える。
//

import SwiftUI

@MainActor
struct WeekCopyView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var sourceWeekKey: String
    @State private var showsReplaceConfirmation = false
    @State private var isSaving = false
    @State private var failureMessage: String?

    init(model: AppModel) {
        self.model = model
        _sourceWeekKey = State(initialValue: WeekCalendar.weekKey(model.selectedWeekKey, offsetByWeeks: -1) ?? model.selectedWeekKey)
    }

    var body: some View {
        let availability = model.copyAvailability(from: sourceWeekKey)
        let sourceCount = model.data.plan(weekKey: sourceWeekKey)?.dishes.count ?? 0
        NavigationStack {
            Form {
                Section("コピー元の週") {
                    HStack {
                        Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                            .accessibilityLabel("前の週")
                        Spacer()
                        VStack {
                            Text(WeekCalendar.weekLabel(weekKey: sourceWeekKey))
                                .multilineTextAlignment(.center)
                            Text("料理 \(sourceCount)件")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { shift(1) } label: { Image(systemName: "chevron.right") }
                            .accessibilityLabel("次の週")
                    }
                    .buttonStyle(.borderless)
                }
                Section {
                    Text(WeekCalendar.weekLabel(weekKey: model.selectedWeekKey))
                } header: {
                    Text("コピー先の週（表示中の週）")
                } footer: {
                    Text("曜日、料理、人数、並び順をコピーします。コピー元の献立は変更しません。コピー先の買い物リストは作り直され、購入済み・削除の状態はリセットされます。")
                }
                Section {
                    Button("コピーする") {
                        if case .ready(true) = availability { showsReplaceConfirmation = true } else { Task { await copy() } }
                    }
                    .disabled(isSaving || !isReady(availability))
                    switch availability {
                    case .sameWeek: Text("コピー元とコピー先が同じ週です。").foregroundStyle(.secondary)
                    case .sourceEmpty: Text("コピー元の週に献立がありません。").foregroundStyle(.secondary)
                    case .ready(true): Text("コピー先の週の献立は置き換えられます。").foregroundStyle(.secondary)
                    case .ready(false): EmptyView()
                    }
                }
            }
            .navigationTitle("献立をコピー")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }.disabled(isSaving)
                }
            }
            .confirmationDialog("コピー先の週の献立を置き換えますか？", isPresented: $showsReplaceConfirmation, titleVisibility: .visible) {
                Button("置き換える", role: .destructive) { Task { await copy() } }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("表示中の週の献立は、すべてコピー元の献立に置き換わります。")
            }
            .alert("コピーできませんでした", isPresented: Binding(get: { failureMessage != nil }, set: { if !$0 { failureMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failureMessage ?? "")
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func isReady(_ availability: WeekCopyAvailability) -> Bool {
        if case .ready = availability { return true }
        return false
    }

    private func shift(_ weeks: Int) {
        if let key = WeekCalendar.weekKey(sourceWeekKey, offsetByWeeks: weeks) { sourceWeekKey = key }
    }

    private func copy() async {
        isSaving = true
        let status = await model.copyWeek(from: sourceWeekKey)
        isSaving = false
        switch status {
        case .committed: dismiss()
        case .notCommitted: failureMessage = "コピーできませんでした。献立は変更されていません。もう一度お試しください。"
        case .unknown: failureMessage = SaveMessages.failure(for: .unknown)
        }
    }
}
