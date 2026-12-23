import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ScriptListView: View {
    @ObservedObject var store: ScriptStore
    private let externalSelectedScriptID: Binding<UUID?>?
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

    @State private var pendingDeleteScript: ScriptItem? = nil
    @State private var pendingDeleteSession: String? = nil
    @State private var importFeedbackTitle: String = ""
    @State private var importFeedbackMessage: String = ""
    @State private var showImportFeedbackAlert: Bool = false
    @State private var lastImportedFirstID: UUID? = nil
    @State private var isImporting: Bool = false

    /// Primary initializer using `store.selectedScriptID` as the single source of truth.
    init(
        store: ScriptStore,
        onSelect: ((ScriptItem) -> Void)? = nil
    ) {
        self.store = store
        self.externalSelectedScriptID = nil
        self.onSelect = onSelect
    }

    /// Backward-compatible initializer preserving existing caller signature while delegating selection to `store`.
    init(
        store: ScriptStore,
        selectedScriptID: Binding<UUID?>,
        onSelect: ((ScriptItem) -> Void)? = nil
    ) {
        self.store = store
        self.externalSelectedScriptID = selectedScriptID
        self.onSelect = onSelect
    }

    private var activeSelectedID: UUID? {
        store.selectedScriptID
    }

    private func setSelectedScriptID(_ id: UUID?) {
        store.selectedScriptID = id
        if let external = externalSelectedScriptID, external.wrappedValue != id {
            external.wrappedValue = id
        }
    }

    private var isFiltered: Bool {
        selectedCategory != "全部"
            || selectedSessionDate != nil
            || onlyUndone
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var indexedFilteredScripts: [(fullIndex: Int, item: ScriptItem)] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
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
                let matched = item.title.localizedCaseInsensitiveContains(query)
                    || item.category.localizedCaseInsensitiveContains(query)
                    || (item.sessionDate?.localizedCaseInsensitiveContains(query) ?? false)
                    || (item.actor?.localizedCaseInsensitiveContains(query) ?? false)
                    || item.content.localizedCaseInsensitiveContains(query)
                if !matched {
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
            attachAlertsAndObservers(to: attachSheetsAndToolbar(to: mainContent))
        }
        .preferredColorScheme(.dark)
    }

    private func attachSheetsAndToolbar<Content: View>(to content: Content) -> some View {
        content
            .navigationTitle("口播拍摄队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.json, .plainText],
                allowsMultipleSelection: false
            ) { result in
                handleFileImportResult(result)
            }
            .sheet(item: $editingScript) { item in
                editScriptSheet(for: item)
            }
            .sheet(isPresented: $isCreatingNew) {
                createScriptSheet
            }
    }

    private func attachAlertsAndObservers<Content: View>(to content: Content) -> some View {
        content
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
                    setSelectedScriptID(store.selectedScriptID)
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
                    setSelectedScriptID(store.selectedScriptID)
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
                        setSelectedScriptID(firstItem.id)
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
            .onChange(of: store.allSessionDates) { _, dates in
                if let current = selectedSessionDate, !dates.contains(current) {
                    selectedSessionDate = nil
                }
            }
            .onChange(of: isFiltered) { _, filtered in
                if filtered && editMode == .active {
                    editMode = .inactive
                }
            }
    }

    private var mainContent: some View {
        let filteredScripts = indexedFilteredScripts
        return VStack(spacing: 0) {
            // 1. Top 3 Quick Entry Actions (File / Clipboard / New)
            quickActionStrip
                .disabled(isImporting)
                .opacity(isImporting ? 0.6 : 1.0)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if isImporting {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.yellow)
                        .scaleEffect(0.8)
                    Text("正在后台解析导入脚本...")
                        .font(.caption.weight(.medium))
                        .foregroundColor(.yellow)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }

            // 2. Storage Error Banner (if any)
            if let storageError = store.storageErrorMessage {
                storageErrorBanner(storageError)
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
            if filteredScripts.isEmpty {
                emptyStateView
            } else {
                scriptQueueList(filteredScripts: filteredScripts)
            }
        }
    }

    private func storageErrorBanner(_ storageError: String) -> some View {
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

    private func scriptQueueList(filteredScripts: [(fullIndex: Int, item: ScriptItem)]) -> some View {
        List {
            ForEach(filteredScripts, id: \.item.id) { entry in
                scriptRow(item: entry.item, fullIndex: entry.fullIndex)
                    .listRowBackground(
                        activeSelectedID == entry.item.id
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

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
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

    private func editScriptSheet(for item: ScriptItem) -> some View {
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
                setSelectedScriptID(updated.id)
                onSelect?(updated)
            }
        )
    }

    private var createScriptSheet: some View {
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
                setSelectedScriptID(created.id)
                onSelect?(created)
                dismiss()
            }
        )
    }

    // MARK: - Top 3 Action Buttons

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
        let isSelected = (activeSelectedID == item.id)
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
            setSelectedScriptID(item.id)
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
            Text(isFiltered ? "可清除搜索词或切换场次/产品线" : "支持文件导入 JSON/TXT、微信/文件「用原感提词打开」或剪贴板批量拆条")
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

    // MARK: - Import Handlers (Off-Main Async Decoding)

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            isImporting = true
            Task { @MainActor in
                defer { isImporting = false }
                do {
                    guard let imported = try await store.importFromFileURLAsync(url, replaceMode: .append) else {
                        return
                    }
                    setSelectedScriptID(imported.firstImportedID ?? store.selectedScriptID)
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

        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                guard let imported = try await store.importFromTextAsync(raw, filename: nil, replaceMode: .append) else {
                    return
                }
                if imported.importedCount > 0 {
                    setSelectedScriptID(imported.firstImportedID ?? store.selectedScriptID)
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
            } catch {
                lastImportedFirstID = nil
                importFeedbackTitle = "剪贴板导入失败"
                importFeedbackMessage = error.localizedDescription
                showImportFeedbackAlert = true
            }
        }
    }
}

// MARK: - Dynamic Category Script Editor

struct ScriptEditorView: View {
    private static let asyncParseCharThreshold = 1500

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
    @State private var displaySpokenCount: Int = 0
    @State private var displayDurationText: String = "0秒"
    @State private var statsTask: Task<Void, Never>? = nil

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

    private func scheduleStatsUpdate(for text: String) {
        statsTask?.cancel()
        if text.count <= Self.asyncParseCharThreshold {
            let parsed = ScriptTextParser.parse(text)
            displaySpokenCount = parsed.spokenCharCount
            displayDurationText = parsed.formattedDuration
            return
        }

        statsTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let parsed = await Task.detached(priority: .userInitiated) {
                ScriptTextParser.parse(text)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                displaySpokenCount = parsed.spokenCharCount
                displayDurationText = parsed.formattedDuration
            }
        }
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
                        Text("演员需念 \(displaySpokenCount) 字 · \(displayDurationText)")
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
                scheduleStatsUpdate(for: content)
            }
            .onChange(of: content) { _, newValue in
                scheduleStatsUpdate(for: newValue)
            }
            .onDisappear {
                statsTask?.cancel()
            }
        }
        .preferredColorScheme(.dark)
    }
}
