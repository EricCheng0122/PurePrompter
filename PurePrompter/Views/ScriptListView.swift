import SwiftUI
import UIKit

struct ScriptListView: View {
    @ObservedObject var store: ScriptStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCategory: String = "全部"
    @State private var editingScript: ScriptItem?
    @State private var isCreatingNew = false
    @State private var pasteBanner: String?

    private var filteredScripts: [ScriptItem] {
        if selectedCategory == "全部" {
            return store.scripts
        }
        return store.scripts.filter { $0.category == selectedCategory }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // One-tap paste from WeChat / Feishu clipboard
                Button {
                    pasteFromClipboard()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.on.clipboard.fill")
                        Text("一键粘贴剪贴板新建口播稿")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.yellow)
                    .foregroundColor(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal)
                .padding(.top, 10)

                if let pasteBanner {
                    Text(pasteBanner)
                        .font(.caption)
                        .foregroundColor(.yellow)
                        .padding(.top, 6)
                }

                if let storageError = store.storageErrorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                        Text(storageError)
                            .font(.caption)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        Button {
                            store.storageErrorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.bold())
                        }
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal)
                    .padding(.top, 8)
                }

                // Product category filter strip
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ScriptStore.defaultCategories, id: \.self) { category in
                            Button {
                                selectedCategory = category
                            } label: {
                                Text(category)
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        selectedCategory == category
                                        ? Color.white
                                        : Color.white.opacity(0.12)
                                    )
                                    .foregroundColor(selectedCategory == category ? .black : .white)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 12)
                }

                // Script list (shows clean empty state when user deletes all scripts)
                if filteredScripts.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "doc.text")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text("暂无口播脚本")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        Text("点上方黄色按钮一键粘贴剪贴板，或点右上角「+」新建")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    List {
                    ForEach(filteredScripts) { item in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    if store.selectedScriptID == item.id {
                                        Text("当前")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.yellow)
                                            .foregroundColor(.black)
                                            .clipShape(Capsule())
                                    }
                                    Text(item.title)
                                        .font(.headline)
                                        .lineLimit(1)
                                }

                                Text(item.content.replacingOccurrences(of: "\n", with: " "))
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)

                                HStack(spacing: 8) {
                                    Text(item.category)
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.white.opacity(0.1))
                                        .clipShape(Capsule())
                                    Text("\(item.content.count) 字")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }

                            Spacer()

                            Button {
                                editingScript = item
                            } label: {
                                Image(systemName: "pencil.circle.fill")
                                    .font(.title2)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.select(item)
                            dismiss()
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteScript(item)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("口播脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isCreatingNew = true
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.bold)
                    }
                }
            }
            .sheet(item: $editingScript) { item in
                ScriptEditorView(
                    existing: item,
                    onSave: { title, category, content in
                        var updated = item
                        updated.title = title
                        updated.category = category
                        updated.content = content
                        store.updateScript(updated)
                        store.select(updated)
                    }
                )
            }
            .sheet(isPresented: $isCreatingNew) {
                ScriptEditorView(
                    existing: nil,
                    defaultCategory: selectedCategory == "全部" ? "红参黄芪阿胶饮" : selectedCategory,
                    onSave: { title, category, content in
                        store.addScript(title: title, category: category, content: content)
                        dismiss()
                    }
                )
            }
        }
    }

    private func pasteFromClipboard() {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            pasteBanner = "剪贴板里还没有文字，请先在微信或飞书复制口播稿"
            return
        }
        let category = selectedCategory == "全部" ? "通用" : selectedCategory
        let title = store.autoTitle(from: raw)
        store.addScript(title: title, category: category, content: raw)
        dismiss()
    }
}

struct ScriptEditorView: View {
    let existing: ScriptItem?
    var defaultCategory: String = "红参黄芪阿胶饮"
    let onSave: (String, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String = ""
    @State private var category: String = "红参黄芪阿胶饮"
    @State private var content: String = ""

    private let editableCategories = ["哈药钙铁锌", "哈药朴雪", "红参黄芪阿胶饮", "通用"]

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("标题（留空自动取首行）", text: $title)
                    Picker("所属产品", selection: $category) {
                        ForEach(editableCategories, id: \.self) { cat in
                            Text(cat).tag(cat)
                        }
                    }
                }

                Section {
                    TextEditor(text: $content)
                        .frame(minHeight: 260)
                        .font(.body)
                } header: {
                    HStack {
                        Text("口播文案（\(content.count) 字）")
                        Spacer()
                        Button("粘贴剪贴板") {
                            if let clip = UIPasteboard.general.string {
                                content = clip
                            }
                        }
                        .font(.caption.bold())
                    }
                } footer: {
                    Text("提示：首段（第一个换行/空行前）会在提词器中自动以暖黄色高亮，方便一眼看清前 3 秒黄金钩子。")
                }
            }
            .navigationTitle(existing == nil ? "新建口播稿" : "编辑口播稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存并使用") {
                        let cleanContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanContent.isEmpty else { return }
                        onSave(title, category, cleanContent)
                        dismiss()
                    }
                    .fontWeight(.bold)
                    .disabled(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    title = existing.title
                    category = existing.category
                    content = existing.content
                } else {
                    category = defaultCategory
                }
            }
        }
    }
}
