import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CoreImage
import CoreImage.CIFilterBuiltins

struct ScriptListView: View {
    @ObservedObject var store: ScriptStore
    @Binding var selectedScriptID: UUID?
    var onSelect: ((ScriptItem) -> Void)?

    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var selectedCategory: String = "全部"
    @State private var selectedSessionDate: String? = nil
    @State private var onlyUndone: Bool = false
    @State private var editMode: EditMode = .inactive

    @State private var editingScript: ScriptItem?
    @State private var isCreatingNew: Bool = false
    @State private var showFileImporter: Bool = false
    @State private var showLocalTransferSheet: Bool = false

    @State private var pendingDeleteScript: ScriptItem? = nil
    @State private var pendingDeleteSession: String? = nil
    @State private var importFeedbackTitle: String = ""
    @State private var importFeedbackMessage: String = ""
    @State private var showImportFeedbackAlert: Bool = false
    @State private var lastImportedFirstID: UUID? = nil

    init(
        store: ScriptStore,
        selectedScriptID: Binding<UUID?>,
        onSelect: ((ScriptItem) -> Void)? = nil
    ) {
        self.store = store
        self._selectedScriptID = selectedScriptID
        self.onSelect = onSelect
    }

    init(store: ScriptStore) {
        self.store = store
        self._selectedScriptID = Binding(
            get: { store.selectedScriptID },
            set: { store.selectedScriptID = $0 }
        )
        self.onSelect = nil
    }

    private var isFiltered: Bool {
        selectedCategory != "全部"
            || selectedSessionDate != nil
            || onlyUndone
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var indexedFilteredScripts: [(fullIndex: Int, item: ScriptItem)] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.scripts.enumerated().compactMap { idx, item in
            if selectedCategory != "全部" && item.category != selectedCategory {
                return nil
            }
            if let session = selectedSessionDate, item.sessionDate != session {
                return nil
            }
            if onlyUndone && item.isDone {
                return nil
            }
            if !query.isEmpty {
                let hay = "\(item.title) \(item.category) \(item.content) \(item.sessionDate ?? "") \(item.actor ?? "")".lowercased()
                if !hay.contains(query) {
                    return nil
                }
            }
            return (idx, item)
        }
    }

    private var doneCount: Int {
        store.scripts.filter(\.isDone).count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 1. Top 4 Quick Entry Actions (File / LAN / Clipboard / New)
                quickActionStrip
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                // 2. Storage Error Banner (if any)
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
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                }

                // 3. Inline Search + Progress + Undone Filter + Reorder Toggle
                searchAndFilterBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)

                // 4. Optional Session Date Filter Strip
                if !store.allSessionDates.isEmpty {
                    sessionDateStrip
                        .padding(.bottom, 6)
                }

                // 5. Dynamic Product Category Filter Strip
                categoryFilterStrip
                    .padding(.bottom, 8)

                Divider()
                    .background(Color.white.opacity(0.12))

                // 6. Shoot-Order Script Queue
                if indexedFilteredScripts.isEmpty {
                    emptyStateView
                } else {
                    List {
                        ForEach(indexedFilteredScripts, id: \.item.id) { entry in
                            scriptRow(item: entry.item, fullIndex: entry.fullIndex)
                                .listRowBackground(
                                    selectedScriptID == entry.item.id
                                    ? Color.yellow.opacity(0.09)
                                    : Color.clear
                                )
                                .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                                .moveDisabled(isFiltered)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        pendingDeleteScript = entry.item
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        store.toggleDone(id: entry.item.id)
                                    } label: {
                                        Label(
                                            entry.item.isDone ? "标未拍" : "标已拍",
                                            systemImage: entry.item.isDone ? "arrow.uturn.backward.circle" : "checkmark.circle.fill"
                                        )
                                    }
                                    .tint(entry.item.isDone ? .orange : .green)
                                }
                        }
                        .onMove { offsets, destination in
                            guard !isFiltered else { return }
                            store.moveScripts(fromOffsets: offsets, toOffset: destination)
                        }
                    }
                    .listStyle(.plain)
                    .environment(\.editMode, $editMode)
                }
            }
            .navigationTitle("口播拍摄队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !isFiltered && store.scripts.count >= 2 {
                        Button(editMode == .active ? "完成" : "调序") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                editMode = (editMode == .active) ? .inactive : .active
                            }
                        }
                        .fontWeight(editMode == .active ? .bold : .regular)
                        .foregroundColor(editMode == .active ? .yellow : .white)
                    }
                    Button {
                        isCreatingNew = true
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.bold)
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.json, .plainText],
                allowsMultipleSelection: false
            ) { result in
                handleFileImportResult(result)
            }
            .sheet(isPresented: $showLocalTransferSheet) {
                LocalTransferSheet(store: store)
            }
            .sheet(item: $editingScript) { item in
                ScriptEditorView(
                    existing: item,
                    availableCategories: store.allCategories,
                    defaultCategory: item.category,
                    onSave: { title, category, content in
                        var updated = item
                        updated.title = title
                        updated.category = category
                        updated.content = content
                        store.updateScript(updated)
                        selectedScriptID = updated.id
                        store.select(updated)
                        onSelect?(updated)
                    }
                )
            }
            .sheet(isPresented: $isCreatingNew) {
                ScriptEditorView(
                    existing: nil,
                    availableCategories: store.allCategories,
                    defaultCategory: selectedCategory == "全部" ? ScriptItem.defaultCategory : selectedCategory,
                    onSave: { title, category, content in
                        let created = store.addScript(
                            title: title,
                            category: category,
                            content: content,
                            sessionDate: selectedSessionDate
                        )
                        selectedScriptID = created.id
                        onSelect?(created)
                        dismiss()
                    }
                )
            }
            .alert(
                "确认删除这条脚本？",
                isPresented: Binding(
                    get: { pendingDeleteScript != nil },
                    set: { if !$0 { pendingDeleteScript = nil } }
                ),
                presenting: pendingDeleteScript
            ) { item in
                Button("删除", role: .destructive) {
                    store.deleteScript(item)
                    selectedScriptID = store.selectedScriptID
                    pendingDeleteScript = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteScript = nil
                }
            } message: { item in
                Text("将永久删除「\(item.title)」（\(item.spokenCharCount) 念字），删除后无法恢复。")
            }
            .alert(
                "删除整日场次？",
                isPresented: Binding(
                    get: { pendingDeleteSession != nil },
                    set: { if !$0 { pendingDeleteSession = nil } }
                ),
                presenting: pendingDeleteSession
            ) { session in
                Button("删除该日全部脚本", role: .destructive) {
                    store.deleteSession(sessionDate: session)
                    if selectedSessionDate == session {
                        selectedSessionDate = nil
                    }
                    selectedScriptID = store.selectedScriptID
                    pendingDeleteSession = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteSession = nil
                }
            } message: { session in
                Text("将清空「\(session)」场次的全部口播脚本，请确认已拍完或已备份。")
            }
            .alert(importFeedbackTitle, isPresented: $showImportFeedbackAlert) {
                if let firstID = lastImportedFirstID,
                   let firstItem = store.scripts.first(where: { $0.id == firstID }) {
                    Button("立即开拍首条") {
                        selectedScriptID = firstItem.id
                        store.select(firstItem)
                        onSelect?(firstItem)
                        dismiss()
                    }
                }
                Button("留在队列", role: .cancel) {}
            } message: {
                Text(importFeedbackMessage)
            }
            .onChange(of: store.filterCategories) { _, categories in
                if !categories.contains(selectedCategory) {
                    selectedCategory = "全部"
                }
            }
            .onChange(of: isFiltered) { _, filtered in
                if filtered && editMode == .active {
                    editMode = .inactive
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Top 4 Action Buttons

    private var quickActionStrip: some View {
        HStack(spacing: 8) {
            quickActionButton(
                icon: "doc.badge.plus",
                title: "文件导入",
                accent: .yellow,
                isPrimary: true
            ) {
                showFileImporter = true
            }

            quickActionButton(
                icon: "wifi",
                title: "局域网传稿",
                accent: .cyan,
                isPrimary: false
            ) {
                showLocalTransferSheet = true
            }

            quickActionButton(
                icon: "doc.on.clipboard",
                title: "剪贴板拆条",
                accent: .white,
                isPrimary: false
            ) {
                importFromClipboardSmart()
            }

            quickActionButton(
                icon: "square.and.pencil",
                title: "新建",
                accent: .white,
                isPrimary: false
            ) {
                isCreatingNew = true
            }
        }
    }

    private func quickActionButton(
        icon: String,
        title: String,
        accent: Color,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(isPrimary ? Color.yellow : Color.white.opacity(0.11))
            .foregroundColor(isPrimary ? .black : accent)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isPrimary ? Color.clear : Color.white.opacity(0.14), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Search & Filter Strips

    private var searchAndFilterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                TextField("搜标题 / 产品 / 台词", text: $searchText)
                    .font(.system(size: 14))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Color.white.opacity(0.09))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            Button {
                onlyUndone.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: onlyUndone ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.system(size: 12, weight: .bold))
                    Text(onlyUndone ? "未拍" : "\(doneCount)/\(store.scripts.count)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(onlyUndone ? Color.green.opacity(0.28) : Color.white.opacity(0.09))
                .foregroundColor(onlyUndone ? .green : .white.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(onlyUndone ? Color.green.opacity(0.7) : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var sessionDateStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    selectedSessionDate = nil
                } label: {
                    Text("全部场次")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(selectedSessionDate == nil ? Color.cyan : Color.white.opacity(0.09))
                        .foregroundColor(selectedSessionDate == nil ? .black : .white.opacity(0.85))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                ForEach(store.allSessionDates, id: \.self) { session in
                    let isSelected = (selectedSessionDate == session)
                    Button {
                        selectedSessionDate = isSelected ? nil : session
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                                .font(.system(size: 10, weight: .bold))
                            Text("\(session) 场")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.cyan : Color.white.opacity(0.09))
                        .foregroundColor(isSelected ? .black : .cyan)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            pendingDeleteSession = session
                        } label: {
                            Label("删除 \(session) 场次全部脚本", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var categoryFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.filterCategories, id: \.self) { category in
                    let isSelected = (selectedCategory == category)
                    Button {
                        selectedCategory = category
                    } label: {
                        Text(category)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(isSelected ? Color.white : Color.white.opacity(0.11))
                            .foregroundColor(isSelected ? .black : .white)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
    }

    // MARK: - Script Queue Row

    private func scriptRow(item: ScriptItem, fullIndex: Int) -> some View {
        let isSelected = (selectedScriptID == item.id)
        let parsed = item.parsed

        return HStack(alignment: .top, spacing: 10) {
            // One-tap Done Checkmark
            Button {
                store.toggleDone(id: item.id)
            } label: {
                Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(item.isDone ? .green : .white.opacity(0.35))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    // Shoot-order badge (#01, #02...)
                    Text(item.displayOrderLabel(index: fullIndex))
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.yellow : Color.white.opacity(0.14))
                        .foregroundColor(isSelected ? .black : .white)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    if isSelected {
                        Text("当前")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.yellow.opacity(0.25))
                            .foregroundColor(.yellow)
                            .clipShape(Capsule())
                    }

                    Text(item.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(item.isDone ? .secondary : .white)
                        .strikethrough(item.isDone, color: .secondary)
                        .lineLimit(1)
                }

                Text(parsed.displayText.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    Text(item.category)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.10))
                        .foregroundColor(.white.opacity(0.88))
                        .clipShape(Capsule())

                    if let session = item.sessionDate, !session.isEmpty {
                        Text(session)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.18))
                            .foregroundColor(.cyan)
                            .clipShape(Capsule())
                    }

                    Text("\(parsed.spokenCharCount) 念字 · \(parsed.formattedDuration)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(.yellow.opacity(0.88))
                }
            }

            Spacer(minLength: 4)

            Button {
                editingScript = item
            } label: {
                Image(systemName: "pencil.circle.fill")
                    .font(.title2)
                    .foregroundColor(.secondary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard editMode != .active else { return }
            selectedScriptID = item.id
            store.select(item)
            onSelect?(item)
            dismiss()
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: isFiltered ? "line.3.horizontal.decrease.circle" : "doc.text")
                .font(.system(size: 38))
                .foregroundColor(.secondary)
            Text(isFiltered ? "当前筛选条件下没有脚本" : "暂无口播脚本")
                .font(.headline)
                .foregroundColor(.secondary)
            Text(isFiltered ? "可清除搜索词或切换场次/产品线" : "支持直接导入 JSON/TXT、局域网电脑拖入或剪贴板批量拆条")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if isFiltered {
                Button("清除全部筛选") {
                    searchText = ""
                    selectedCategory = "全部"
                    selectedSessionDate = nil
                    onlyUndone = false
                }
                .font(.subheadline.bold())
                .foregroundColor(.yellow)
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Import Handlers

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let imported = try store.importFromFileURL(url, replaceSession: false)
                selectedScriptID = imported.firstImportedID ?? store.selectedScriptID
                lastImportedFirstID = imported.firstImportedID
                importFeedbackTitle = "导入成功"
                importFeedbackMessage = imported.summary
                showImportFeedbackAlert = true
            } catch {
                lastImportedFirstID = nil
                importFeedbackTitle = "导入失败"
                importFeedbackMessage = error.localizedDescription
                showImportFeedbackAlert = true
            }
        case .failure(let error):
            lastImportedFirstID = nil
            importFeedbackTitle = "无法打开文件"
            importFeedbackMessage = error.localizedDescription
            showImportFeedbackAlert = true
        }
    }

    private func importFromClipboardSmart() {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            lastImportedFirstID = nil
            importFeedbackTitle = "剪贴板为空"
            importFeedbackMessage = "请先在微信、飞书或电脑端复制提词 JSON 或口播文案，再点击导入。"
            showImportFeedbackAlert = true
            return
        }

        let imported = store.importFromText(raw, filename: nil, replaceSession: false)
        if imported.importedCount > 0 {
            selectedScriptID = imported.firstImportedID ?? store.selectedScriptID
            lastImportedFirstID = imported.firstImportedID
            importFeedbackTitle = "剪贴板导入成功"
            importFeedbackMessage = imported.summary
            showImportFeedbackAlert = true
        } else {
            lastImportedFirstID = nil
            importFeedbackTitle = "未能识别有效文案"
            importFeedbackMessage = imported.summary
            showImportFeedbackAlert = true
        }
    }
}

// MARK: - Local Wi-Fi Transfer & Backup Sheet

private struct LocalTransferSheet: View {
    @ObservedObject var store: ScriptStore
    @StateObject private var server = LocalTransferServer()
    @Environment(\.dismiss) private var dismiss
    @State private var copiedAddress: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Status Card
                    VStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(server.isRunning && server.serverURLString != nil ? Color.green : Color.orange)
                                .frame(width: 10, height: 10)
                            Text(server.isRunning && server.serverURLString != nil ? "局域网服务运行中" : "正在启动局域网服务...")
                                .font(.system(size: 15, weight: .bold))
                        }

                        if let urlStr = server.serverURLString {
                            VStack(spacing: 12) {
                                Text(urlStr)
                                    .font(.system(size: 20, weight: .heavy, design: .monospaced))
                                    .foregroundColor(.yellow)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity)
                                    .background(Color.black.opacity(0.45))
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(Color.yellow.opacity(0.55), lineWidth: 1)
                                    )

                                if let qrImage = generateQRCode(from: urlStr) {
                                    Image(uiImage: qrImage)
                                        .interpolation(.none)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 156, height: 156)
                                        .padding(10)
                                        .background(Color.white)
                                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }

                                Button {
                                    UIPasteboard.general.string = urlStr
                                    copiedAddress = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        copiedAddress = false
                                    }
                                } label: {
                                    Label(copiedAddress ? "已复制网址" : "复制局域网网址", systemImage: copiedAddress ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 18)
                                        .frame(height: 38)
                                        .background(Color.yellow)
                                        .clipShape(Capsule())
                                }
                            }
                        }

                        if let err = server.errorMessage {
                            Text(err)
                                .font(.caption)
                                .foregroundColor(.red)
                                .multilineTextAlignment(.center)
                        }

                        if !server.lastEventMessage.isEmpty {
                            Text(server.lastEventMessage)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.cyan)
                                .multilineTextAlignment(.center)
                                .padding(.top, 2)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity)
                    .background(Color.white.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

                    // Usage Guide
                    VStack(alignment: .leading, spacing: 8) {
                        Text("使用方式（同一 Wi-Fi / 热点下）")
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                        Text("1. 在 Windows / Mac 浏览器输入上方网址")
                        Text("2. 直接拖入筹备生成的 {MMDD}提词导入.json 或 {MMDD}题词.txt")
                        Text("3. 也可在网页中一键「下载全部剧本 JSON 备份」，防止重装丢失")
                        Text("4. 关闭本页面后局域网服务会自动停止，零后台耗电")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(16)
            }
            .navigationTitle("局域网传稿与备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("重启服务") {
                        server.start(port: 8765)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        server.stop()
                        dismiss()
                    }
                    .bold()
                }
            }
            .onAppear {
                ScriptImportBus.shared.attach(store: store)
                server.start(port: 8765)
            }
            .onDisappear {
                server.stop()
            }
        }
        .preferredColorScheme(.dark)
    }

    private func generateQRCode(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Dynamic Category Script Editor

struct ScriptEditorView: View {
    let existing: ScriptItem?
    let availableCategories: [String]
    var defaultCategory: String = ScriptItem.defaultCategory
    let onSave: (String, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String = ""
    @State private var selectedCategory: String = ScriptItem.defaultCategory
    @State private var customCategory: String = ""
    @State private var isUsingCustomCategory: Bool = false
    @State private var content: String = ""

    private var pickerCategories: [String] {
        var list = availableCategories
        if !list.contains(ScriptItem.defaultCategory) {
            list.append(ScriptItem.defaultCategory)
        }
        if !selectedCategory.isEmpty && !list.contains(selectedCategory) {
            list.insert(selectedCategory, at: 0)
        }
        return list
    }

    private var finalCategory: String {
        if isUsingCustomCategory {
            let trimmed = customCategory.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? ScriptItem.defaultCategory : trimmed
        }
        return selectedCategory.isEmpty ? ScriptItem.defaultCategory : selectedCategory
    }

    private var liveParsed: ParsedScript {
        ScriptTextParser.parse(content)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("标题（留空自动取首行）", text: $title)

                    if !isUsingCustomCategory {
                        Picker("所属产品线", selection: $selectedCategory) {
                            ForEach(pickerCategories, id: \.self) { cat in
                                Text(cat).tag(cat)
                            }
                        }
                    } else {
                        TextField("输入新产品线名称（如：红黑枸杞原浆）", text: $customCategory)
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            isUsingCustomCategory.toggle()
                        }
                    } label: {
                        Label(
                            isUsingCustomCategory ? "改为选择已有产品线" : "新建自定义产品线",
                            systemImage: isUsingCustomCategory ? "list.bullet" : "plus.circle"
                        )
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.yellow)
                    }
                }

                Section {
                    TextEditor(text: $content)
                        .frame(minHeight: 260)
                        .font(.body)
                } header: {
                    HStack {
                        Text("演员需念 \(liveParsed.spokenCharCount) 字 · \(liveParsed.formattedDuration)")
                        Spacer()
                        Button("粘贴剪贴板") {
                            if let clip = UIPasteboard.general.string {
                                content = clip
                            }
                        }
                        .font(.caption.bold())
                    }
                } footer: {
                    Text("提示：首段自动暖黄高亮；括号动作提示（如（举起产品））与行首角色名（如 演员：）会自动弱化显示，不计入念字数也不干扰语音跟读。")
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
                        onSave(title, finalCategory, cleanContent)
                        dismiss()
                    }
                    .fontWeight(.bold)
                    .disabled(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    title = existing.title
                    selectedCategory = existing.category
                    content = existing.content
                } else {
                    selectedCategory = defaultCategory
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
