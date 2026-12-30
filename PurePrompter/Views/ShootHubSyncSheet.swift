import SwiftUI
import UIKit

struct ShootHubSyncSheet: View {
    let onImported: (DecodedScriptBatch, String) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var urlInput: String = ""
    @State private var savedBaseURL: String = ""
    @State private var days: [ShootHubDaySummary] = []
    @State private var isLoadingDays: Bool = false
    @State private var isSyncingDate: String? = nil
    @State private var statusError: String? = nil
    @State private var statusNotice: String? = nil

    private var isConfigured: Bool {
        !savedBaseURL.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("粘贴 ShootHub 看板链接或接口地址", text: $urlInput)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())

                    HStack(spacing: 10) {
                        Button {
                            if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !clip.isEmpty {
                                urlInput = clip
                                saveAndRefresh()
                            } else {
                                statusError = "剪贴板为空，请先复制看板链接或提词接口地址。"
                            }
                        } label: {
                            Label("粘贴并保存", systemImage: "doc.on.clipboard")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(AppleNativeTheme.cameraYellow)
                        }

                        Spacer()

                        Button("保存地址") {
                            saveAndRefresh()
                        }
                        .font(.subheadline.weight(.bold))
                        .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text("ShootHub 云端地址")
                } footer: {
                    Text("直接粘贴手机现场看板链接（https://.../s/...）或提词 JSON 接口地址均可，App 会自动识别接口路径。")
                }

                if let statusError {
                    Section {
                        Label(statusError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                if let statusNotice {
                    Section {
                        Label(statusNotice, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                if isConfigured {
                    Section {
                        Button {
                            syncDay(date: "latest", label: "最新拍摄日")
                        } label: {
                            HStack {
                                Label("一键拉取最新拍摄日提词", systemImage: "icloud.and.arrow.down.fill")
                                    .font(.headline)
                                    .foregroundColor(.black)
                                Spacer()
                                if isSyncingDate == "latest" {
                                    ProgressView()
                                        .tint(.black)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(AppleNativeTheme.cameraYellow)
                        .disabled(isSyncingDate != nil)
                    }

                    Section {
                        if isLoadingDays {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在获取云端拍摄日列表...")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        } else if days.isEmpty {
                            Text("暂未拉取到云端拍摄日，可点右上角刷新重试。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(days) { day in
                                Button {
                                    syncDay(date: day.date, label: "\(day.date) 场次")
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text("\(day.date) 场次")
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundColor(.white)
                                                if let actors = day.actors, !actors.isEmpty {
                                                    Text(actors)
                                                        .font(.caption.weight(.medium))
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(Color.white.opacity(0.12))
                                                        .foregroundColor(.white.opacity(0.85))
                                                        .clipShape(Capsule())
                                                }
                                            }
                                            Text("\(day.scriptCount) 条脚本 · \(day.totalChars ?? 0) 念字")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                        if isSyncingDate == day.date {
                                            ProgressView()
                                                .tint(AppleNativeTheme.cameraYellow)
                                        } else {
                                            Image(systemName: "arrow.down.circle.fill")
                                                .font(.title3)
                                                .foregroundColor(AppleNativeTheme.cameraYellow)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                                .disabled(isSyncingDate != nil)
                            }
                        }
                    } header: {
                        HStack {
                            Text("选择指定拍摄日导入")
                            Spacer()
                            Button("刷新列表") {
                                loadDays()
                            }
                            .font(.caption.bold())
                            .disabled(isLoadingDays)
                        }
                    }
                }
            }
            .navigationTitle("云端提词同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                if isConfigured {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("清除地址", role: .destructive) {
                            ShootHubSyncService.clearBaseURL()
                            savedBaseURL = ""
                            urlInput = ""
                            days = []
                            statusError = nil
                            statusNotice = "已清除云端配置"
                        }
                        .font(.caption)
                    }
                }
            }
            .onAppear {
                let existing = ShootHubSyncService.savedBaseURL()
                savedBaseURL = existing
                urlInput = existing
                if !existing.isEmpty {
                    loadDays()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func saveAndRefresh() {
        statusError = nil
        statusNotice = nil
        do {
            let normalized = try ShootHubSyncService.saveBaseURL(urlInput)
            savedBaseURL = normalized
            urlInput = normalized
            statusNotice = "云端地址已保存"
            loadDays()
        } catch {
            statusError = error.localizedDescription
        }
    }

    private func loadDays() {
        guard !savedBaseURL.isEmpty else { return }
        isLoadingDays = true
        statusError = nil
        let base = savedBaseURL
        Task { @MainActor in
            defer { isLoadingDays = false }
            do {
                days = try await ShootHubSyncService.fetchDays(baseURL: base)
            } catch {
                statusError = error.localizedDescription
            }
        }
    }

    private func syncDay(date: String, label: String) {
        guard !savedBaseURL.isEmpty else {
            statusError = ShootHubSyncError.notConfigured.localizedDescription
            return
        }
        isSyncingDate = date
        statusError = nil
        let base = savedBaseURL
        Task { @MainActor in
            defer { isSyncingDate = nil }
            do {
                let batch = try await ShootHubSyncService.fetchPrompterBatch(baseURL: base, date: date)
                dismiss()
                onImported(batch, "云端同步成功（\(label)）")
            } catch {
                statusError = error.localizedDescription
            }
        }
    }
}
