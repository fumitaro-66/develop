//
//  RecipeEditView.swift
//  週献立めも
//
//  S-03 レシピ登録・編集（screen-design §4）
//  S-02 からシートで開く。保存またはキャンセルのあとは、開いたときのモードの S-02 へ戻る。
//  未保存の変更があるときは、画面を離れる前に確認する（編集を続ける・破棄する・保存する）。
//

import SwiftUI

@MainActor
struct RecipeEditView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var form: RecipeEditForm
    private let original: RecipeEditForm
    @State private var errors: [RecipeInputError] = []
    @State private var showsDiscardConfirmation = false
    @State private var isSaving = false
    @State private var saveFailureMessage: String?

    init(model: AppModel, recipe: RecipeRecord?) {
        self.model = model
        let form = recipe.map(RecipeEditForm.init(recipe:)) ?? RecipeEditForm()
        _form = State(initialValue: form)
        original = form
    }

    private var hasChanges: Bool { form != original }

    var body: some View {
        NavigationStack {
            Form {
                Section("レシピ") {
                    TextField("レシピ名", text: $form.name)
                    errorText(errors.contains(.nameEmpty) ? RecipeEditForm.message(for: .nameEmpty) : nil)
                    HStack {
                        Text("基準人数")
                        TextField("例：2", text: $form.baselineServings)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                        Text("人分")
                    }
                    errorText(errors.contains(.servingsInvalid) ? RecipeEditForm.message(for: .servingsInvalid) : nil)
                }

                Section {
                    ForEach($form.rows) { $row in
                        ingredientRow($row)
                    }
                    // 行の番号が変わるため、表示している誤りは消す（保存のときに検証し直す）
                    .onDelete { form.rows.remove(atOffsets: $0); errors = [] }
                    .onMove { form.rows.move(fromOffsets: $0, toOffset: $1); errors = [] }
                    Button {
                        form.rows.append(.new())
                    } label: {
                        Label("材料を追加", systemImage: "plus.circle")
                    }
                } header: {
                    HStack {
                        Text("材料")
                        Spacer()
                        if form.rows.count > 1 { EditButton().textCase(nil) }
                    }
                } footer: {
                    if form.rows.isEmpty { Text("材料は0件でも保存できます。") }
                }

                Section("参考URL（任意）") {
                    TextField("https://", text: $form.referenceURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    errorText(errors.contains(.referenceURLInvalid) ? RecipeEditForm.message(for: .referenceURLInvalid) : nil)
                }

                Section("メモ（任意）") {
                    TextField("メモ", text: $form.notes, axis: .vertical)
                        .lineLimit(3...10)
                }
            }
            .navigationTitle(form.isNew ? "レシピを追加" : "レシピを編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        if hasChanges { showsDiscardConfirmation = true } else { dismiss() }
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                        .disabled(isSaving)
                }
            }
            .confirmationDialog("保存していない変更があります", isPresented: $showsDiscardConfirmation, titleVisibility: .visible) {
                Button("保存する") { Task { await save() } }
                Button("破棄する", role: .destructive) { dismiss() }
                Button("編集を続ける", role: .cancel) {}
            }
            .alert("保存できませんでした", isPresented: Binding(get: { saveFailureMessage != nil }, set: { if !$0 { saveFailureMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveFailureMessage ?? "")
            }
        }
        // 未保存の変更があるときは、下へのスワイプで閉じない（キャンセルから確認する）
        .interactiveDismissDisabled(hasChanges || isSaving)
    }

    @ViewBuilder
    private func ingredientRow(_ row: Binding<RecipeEditForm.Row>) -> some View {
        // 誤りは検証したときの行の番号で返るため、いまの行の位置で照らし合わせる
        let index = form.rows.firstIndex { $0.id == row.wrappedValue.id } ?? -1
        let rowErrors = errors.filter { $0.rowIndex == index }
        let rowID = row.wrappedValue.id
        VStack(alignment: .leading, spacing: 8) {
            TextField("材料名", text: row.ingredientName)
            Picker("数量の種類", selection: row.quantityType) {
                Text("数値").tag("numeric")
                Text("文字（少々など）").tag("text")
            }
            .pickerStyle(.segmented)
            if row.wrappedValue.quantityType == "numeric" {
                HStack {
                    TextField("数量", text: Binding(get: { row.wrappedValue.numericAmount },
                                                   set: { form.setNumericAmount($0, rowID: rowID) }))
                        .keyboardType(.decimalPad)
                    TextField("単位（g、個など）", text: row.unit)
                }
            } else {
                TextField("数量（少々、適量など）", text: row.textAmount)
            }
            ForEach(Array(rowErrors.enumerated()), id: \.offset) { _, error in
                errorText(RecipeEditForm.message(for: error))
            }
            // 保存値が不正な行は、開いたときから修正するまで誤りを表示する
            if row.wrappedValue.hasUnfixedStoredAmount {
                errorText(RecipeEditForm.unfixedStoredAmountMessage)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func errorText(_ message: String?) -> some View {
        if let message {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }

    // すべての項目と材料行をまとめて検証し、誤りがあれば保存せずに入力を残す
    private func save() async {
        switch form.validate() {
        case let .invalid(errors, _):
            self.errors = errors
        case let .valid(record):
            errors = []
            isSaving = true
            let status = form.isNew ? await model.addRecipe(record) : await model.updateRecipe(record)
            isSaving = false
            if let message = SaveMessages.failure(for: status) {
                saveFailureMessage = message
            } else {
                dismiss()
            }
        }
    }
}
