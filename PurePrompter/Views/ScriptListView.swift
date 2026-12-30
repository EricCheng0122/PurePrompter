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
    @State private var didInitDefaultSession: Bool = false
    @State private var onlyUndone: Bool = false
    @State private var editMode: EditMode = .inactive

    @State private var editingScript: ScriptItem?
    @State private var isCreatingNew: Bool = false
    @State private var showFileImporter: Bool = false
    @State private var showCloudSyncSheet: Bool = false
    @AppStorage(ShootHubSyncService.baseURLDefaultsKey) private var cloudSyncBaseURL: String = ""

    @State private var pendingDeleteScript: ScriptItem? = nil
    @State private var pendingDeleteSession: String? = nil
    @State private var pendingDuplicateBatch: (batch: DecodedScriptBatch, targetSession: String, sourceTitle: String)? = nil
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

    /// True when secondary content filters (search, category, undone) are active.
    /// Session-day filtering still supports manual drag-reordering (`调序`) within that day's shoot queue!
    private var hasSecondaryFilter: Bool {
        selectedCategory != "全部"
            || onlyUndone
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isFiltered: Bool {
        hasSecondaryFilter || selectedSessionDate != nil
    }

    private var resolvePreferredDefaultSessionDate: String? {
        guard !store.scripts.isEmpty else { return nil }
        let today = store.todaySessionDate
        if store.allSessionDates.contains(today) {
            return today
        }
        if let active = store.activeScript {
            let activeSession = store.effectiveSessionDate(for: active)
            if store.allSessionDates.contains(activeSession) {
                return activeSession
            }
        }
        return store.allSessionDates.first
    }

    /// Scripts belonging to the active session (or all sessions if user tapped "全部场次").
    private var currentSessionScripts: [ScriptItem] {
        guard let session = selectedSessionDate else { return store.scripts }
        return store.scripts.filter { store.effectiveSessionDate(for: $0) == session }
    }

    private var indexedFilteredScripts: [(fullIndex: Int, item: ScriptItem)] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var sessionCounter = 0
        let rawMatches: [(fullIndex: Int, item: ScriptItem)] = store.scripts.compactMap { item in
            if let session = selectedSessionDate, store.effectiveSessionDate(for: item) != session {
                return nil
            }
            let localSessionOrder = sessionCounter
            sessionCounter += 1

            if selectedCategory != "全部" && item.category != selectedCategory {
                return nil
            }
            if onlyUndone && item.isDone {
                return nil
            }
            if !query.isEmpty {
                let effSession = store.effectiveSessionDate(for: item)
                let matched = item.title.localizedCaseInsensitiveContains(query)
                    || item.category.localizedCaseInsensitiveContains(query)
                    || effSession.localizedCaseInsensitiveContains(query)
                    || (item.actor?.localizedCaseInsensitiveContains(query) ?? false)
                    || item.content.localizedCaseInsensitiveContains(query)
                if !matched {
                    return nil
                }
            }
            return (localSessionOrder, item)
        }

        // UI-08: Pin the currently active shooting script to the top of the list (disabled during manual drag reorder so indices stay 1:1)
        return ScriptStore.orderedSessionQueue(
            items: rawMatches,
            activeSelectedID: activeSelectedID,
            pinActiveToTop: editMode != .active
        )
    }

    private var doneCountInScope: Int {
        currentSessionScripts.filter(\.isDone).count
    }

    private var totalCountInScope: Int {
        currentSessionScripts.count
    }

    var body: some View {
        NavigationStack {
            attachAlertsAndObservers(to: attachSheetsAndToolbar(to: mainContent))
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if !didInitDefaultSession {
                didInitDefaultSession = true
                selectedSessionDate = resolvePreferredDefaultSessionDate
            }
        }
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
            .sheet(isPresented: $showCloudSyncSheet) {
                ShootHubSyncSheet { batch, title in
                    handleDecodedImportBatch(batch, sourceTitle: title)
                }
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
                        selectedSessionDate = resolvePreferredDefaultSessionDate
                    }
                    setSelectedScriptID(store.selectedScriptID)
                    pendingDeleteSession = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteSession = nil
                }
            } message: { session in
                Text("将清空「\(session)」场次的全部口播脚本，请确认已拍完。")
            }
            .confirmationDialog(
                "检测到「\(pendingDuplicateBatch?.targetSession ?? "") 场次」已有脚本",
                isPresented: Binding(
                    get: { pendingDuplicateBatch != nil },
                    set: { if !$0 { pendingDuplicateBatch = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pending = pendingDuplicateBatch {
                    Button("覆盖更新 \(pending.targetSession) 场次（推荐）") {
                        commitPendingDecodedBatch(pending.batch, targetSession: pending.targetSession, replaceMode: .replaceSession(pending.targetSession), feedbackTitle: pending.sourceTitle)
                        pendingDuplicateBatch = nil
                    }
                    Button("追加到 \(pending.targetSession) 队列末尾") {
                        commitPendingDecodedBatch(pending.batch, targetSession: pending.targetSession, replaceMode: .append, feedbackTitle: pending.sourceTitle)
                        pendingDuplicateBatch = nil
                    }
                }
                Button("取消", role: .cancel) {
                    pendingDuplicateBatch = nil
                }
            } message: {
                if let pending = pendingDuplicateBatch {
                    Text("当前「\(pending.targetSession) 场次」已有 \(store.scriptCount(inSession: pending.targetSession)) 条脚本，新导入共 \(pending.batch.items.count) 条。请选择覆盖更新今日场次还是追加到末尾。")
                }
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
                    selectedSessionDate = resolvePreferredDefaultSessionDate
                } else if selectedSessionDate == nil && !dates.isEmpty && !didInitDefaultSession {
                    didInitDefaultSession = true
                    selectedSessionDate = resolvePreferredDefaultSessionDate
                }
            }
            .onChange(of: hasSecondaryFilter) { _, filtered in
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

            // 3. Daily Shoot Session Strip (Today first — keeps yesterday's scripts out of today's shoot queue!)
            if !store.allSessionDates.isEmpty {
                sessionDateStrip
                    .padding(.bottom, 6)
            }

            // 4. Inline Search + Progress + Undone Filter
            searchAndFilterBar
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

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
                        ? AppleNativeTheme.cameraYellow.opacity(0.11)
                        : Color.clear
                    )
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                    .moveDisabled(hasSecondaryFilter)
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
                guard !hasSecondaryFilter else { return }
                if selectedSessionDate != nil {
                    store.moveScriptsInSubset(
                        subsetIDs: filteredScripts.map(\.item.id),
                        fromOffsets: offsets,
                        toOffset: destination
                    )
                } else {
                    store.moveScripts(fromOffsets: offsets, toOffset: destination)
                }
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
            if !hasSecondaryFilter && totalCountInScope >= 2 {
                Button(editMode == .active ? "完成" : "调序") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        editMode = (editMode == .active) ? .inactive : .active
                    }
                }
                .fontWeight(editMode == .active ? .bold : .regular)
                .foregroundColor(editMode == .active ? AppleNativeTheme.cameraYellow : .white)
            }
            Button {
                showCloudSyncSheet = true
            } label: {
                Image(systemName: "icloud.and.arrow.down")
                    .fontWeight(.semibold)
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
                let targetSession = selectedSessionDate ?? store.todaySessionDate
                let created = store.addScript(
                    title: title,
                    category: category,
                    content: content,
                    sessionDate: targetSession
                )
                selectedSessionDate = store.effectiveSessionDate(for: created)
                setSelectedScriptID(created.id)
                onSelect?(created)
                dismiss()
            }
        )
    }

    // MARK: - Top 3 Action Buttons

    private var quickActionStrip: some View {
        let hasCloudConfig = !cloudSyncBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 8) {
            quickActionButton(
                icon: "icloud.and.arrow.down.fill",
                title: "云端同步",
                subtitle: hasCloudConfig ? "一键拉取最新" : "配置 ShootHub",
                accent: AppleNativeTheme.cameraYellow,
                isPrimary: true
            ) {
                if hasCloudConfig {
                    syncLatestFromCloud()
                } else {
                    showCloudSyncSheet = true
                }
            }

            quickActionButton(
                icon: "doc.badge.plus",
                title: "文件导入",
                subtitle: "JSON / TXT",
                accent: .white,
                isPrimary: false
            ) {
                showFileImporter = true
            }

            quickActionButton(
                icon: "doc.on.clipboard",
                title: "剪贴板拆条",
                subtitle: "归入 \(store.todaySessionDate) 场",
                accent: .white,
                isPrimary: false
            ) {
                importFromClipboardSmart()
            }
        }
    }

    private func quickActionButton(
        icon: String,
        title: String,
        subtitle: String,
        accent: Color,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2.5) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .bold))
                    Text(title)
                        .font(.system(size: 11.5, weight: .bold))
                        .lineLimit(1)
                }
                Text(subtitle)
                    .font(.system(size: 9.5, weight: .medium))
                    .opacity(isPrimary ? 0.78 : 0.6)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(isPrimary ? AppleNativeTheme.cameraYellow : Color.white.opacity(0.10))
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
                    Text(onlyUndone ? "仅未拍" : "\(doneCountInScope)/\(totalCountInScope)")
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
        let today = store.todaySessionDate
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.allSessionDates, id: \.self) { session in
                    let isSelected = (selectedSessionDate == session)
                    let isToday = (session == today)
                    let count = store.scriptCount(inSession: session)
                    Button {
                        selectedSessionDate = session
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                                .font(.system(size: 10, weight: .bold))
                            Text(isToday ? "\(session) 今日场 (\(count))" : "\(session) 历史场 (\(count))")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(isSelected ? AppleNativeTheme.cameraYellow : Color.white.opacity(0.09))
                        .foregroundColor(isSelected ? .black : (isToday ? AppleNativeTheme.cameraYellow : .white.opacity(0.78)))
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

                if store.allSessionDates.count >= 2 {
                    Button {
                        selectedSessionDate = nil
                    } label: {
                        Text("全部场次")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(selectedSessionDate == nil ? Color.white : Color.white.opacity(0.09))
                            .foregroundColor(selectedSessionDate == nil ? .black : .white.opacity(0.7))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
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
                    if isSelected {
                        Text("📌 当前拍摄")
                            .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(AppleNativeTheme.cameraYellow)
                            .foregroundColor(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }

                    // Shoot-order badge (#01, #02...)
                    Text(item.displayOrderLabel(index: fullIndex))
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isSelected ? AppleNativeTheme.cameraYellow.opacity(0.24) : Color.white.opacity(0.14))
                        .foregroundColor(isSelected ? AppleNativeTheme.cameraYellow : .white)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    Text(item.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(item.isDone && !isSelected ? .secondary : .white)
                        .strikethrough(item.isDone && !isSelected, color: .secondary)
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

                    let session = store.effectiveSessionDate(for: item)
                    if !session.isEmpty {
                        Text("\(session) 场")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.09))
                            .foregroundColor(.white.opacity(0.72))
                            .clipShape(Capsule())
                    }

                    Text("\(parsed.spokenCharCount) 念字 · \(parsed.formattedDuration)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(AppleNativeTheme.cameraYellow.opacity(0.92))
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
            Text(isFiltered ? "可清除搜索词或切换场次/产品线" : "支持文件导入 JSON/TXT、微信/文件「用原感相机打开」或剪贴板批量拆条")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if isFiltered {
                Button("清除筛选") {
                    searchText = ""
                    selectedCategory = "全部"
                    onlyUndone = false
                    selectedSessionDate = resolvePreferredDefaultSessionDate
                }
                .font(.subheadline.bold())
                .foregroundColor(AppleNativeTheme.cameraYellow)
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Import Handlers (Off-Main Async Decoding + Same-Day Duplicate Protection)

    private func commitPendingDecodedBatch(
        _ batch: DecodedScriptBatch,
        targetSession: String,
        replaceMode: ScriptImportReplaceMode,
        feedbackTitle: String
    ) {
        let imported = store.commitDecodedBatch(batch, replaceMode: replaceMode)
        selectedSessionDate = imported.sessionDate ?? targetSession
        setSelectedScriptID(imported.firstImportedID ?? store.selectedScriptID)
        lastImportedFirstID = imported.firstImportedID
        importFeedbackTitle = feedbackTitle
        importFeedbackMessage = imported.summary
        showImportFeedbackAlert = true
    }

    private func handleDecodedImportBatch(_ batch: DecodedScriptBatch, sourceTitle: String) {
        guard !batch.items.isEmpty else {
            lastImportedFirstID = nil
            importFeedbackTitle = "未能识别有效文案"
            importFeedbackMessage = "没有找到可导入的口播脚本"
            showImportFeedbackAlert = true
            return
        }
        let targetSession = batch.primarySessionDate ?? store.todaySessionDate
        if store.hasExistingScripts(inSession: targetSession) {
            pendingDuplicateBatch = (batch: batch, targetSession: targetSession, sourceTitle: sourceTitle)
        } else {
            commitPendingDecodedBatch(batch, targetSession: targetSession, replaceMode: .append, feedbackTitle: sourceTitle)
        }
    }

    private func syncLatestFromCloud() {
        let baseURL = ShootHubSyncService.savedBaseURL()
        guard !baseURL.isEmpty else {
            showCloudSyncSheet = true
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let batch = try await ShootHubSyncService.fetchPrompterBatch(baseURL: baseURL, date: "latest")
                handleDecodedImportBatch(batch, sourceTitle: "云端同步成功")
            } catch {
                lastImportedFirstID = nil
                importFeedbackTitle = "云端同步失败"
                importFeedbackMessage = error.localizedDescription
                showImportFeedbackAlert = true
            }
        }
    }

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            isImporting = true
            Task { @MainActor in
                defer { isImporting = false }
                do {
                    let batch = try await Task.detached(priority: .userInitiated) {
                        try ScriptImportCodec.readAndDecodeFileURL(url)
                    }.value
                    handleDecodedImportBatch(batch, sourceTitle: "导入成功")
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
                let batch = try await Task.detached(priority: .userInitiated) {
                    try ScriptImportCodec.decodeClipboardText(raw, filename: nil)
                }.value
                handleDecodedImportBatch(batch, sourceTitle: "剪贴板导入成功")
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
