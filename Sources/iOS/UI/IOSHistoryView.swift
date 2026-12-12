import SwiftUI
import UIKit

struct IOSHistoryView: View {
    @Bindable var coordinator: IOSVoiceCoordinator

    private enum FilterKind: String, CaseIterable, Identifiable {
        case all
        case realtime
        case polished

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .realtime: return "Realtime"
            case .polished: return "已润色"
            }
        }
    }

    @State private var searchText = ""
    @State private var filter: FilterKind = .all
    @State private var selectedEntry: TranscriptEntry?
    @State private var copiedID: UUID?
    @State private var showClearConfirm = false

    private var filteredEntries: [TranscriptEntry] {
        coordinator.history.filter { entry in
            switch filter {
            case .all: break
            case .realtime:
                guard entry.mode == .realtimeWS else { return false }
            case .polished:
                guard entry.wasPolished else { return false }
            }

            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            return entry.finalText.localizedCaseInsensitiveContains(q)
                || entry.rawText.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredEntries.isEmpty {
                    ContentUnavailableView(
                        coordinator.history.isEmpty ? "暂无听写记录" : "无匹配记录",
                        systemImage: "clock"
                    )
                } else {
                    List {
                        Picker("过滤", selection: $filter) {
                            ForEach(FilterKind.allCases) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowSeparator(.hidden)

                        ForEach(filteredEntries) { entry in
                            Button {
                                UIPasteboard.general.string = entry.finalText
                                copiedID = entry.id
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(1200))
                                    if copiedID == entry.id { copiedID = nil }
                                }
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 5) {
                                            Text(entry.createdAt, format: .dateTime.month().day().hour().minute())
                                                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                                .foregroundStyle(.secondary)

                                            Text("·")
                                                .foregroundStyle(.tertiary)

                                            Text(VoiceInputFormatting.compactSeconds(entry.duration))
                                                .font(.system(size: 11.5).monospacedDigit())
                                                .foregroundStyle(.tertiary)

                                            if entry.wasPolished {
                                                Circle()
                                                    .fill(Color.accentColor)
                                                    .frame(width: 5, height: 5)
                                            }
                                        }

                                        Text(entry.finalText)
                                            .font(.system(size: 14.5))
                                            .foregroundStyle(.primary)
                                            .lineLimit(3)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }

                                    if copiedID == entry.id {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(VoiceInputTheme.emerald)
                                            .padding(.top, 2)
                                    }

                                    Button {
                                        selectedEntry = entry
                                    } label: {
                                        Image(systemName: "info.circle")
                                            .font(.system(size: 15))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    Task { await coordinator.deleteHistoryEntry(id: entry.id) }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("历史")
            .searchable(text: $searchText, prompt: "搜索")
            .toolbar {
                if !coordinator.history.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
            .alert("确认清空所有历史记录？", isPresented: $showClearConfirm) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) {
                    Task { await coordinator.clearHistory() }
                }
            }
            .sheet(item: $selectedEntry) { entry in
                IOSHistoryDetailSheet(entry: entry)
            }
        }
    }
}

private struct IOSHistoryDetailSheet: View {
    let entry: TranscriptEntry
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if entry.wasPolished, let polished = entry.polishedText {
                    Section("润色后") {
                        Text(polished)
                            .textSelection(.enabled)
                    }
                    Section("原文") {
                        Text(entry.rawText)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } else {
                    Section("转写") {
                        Text(entry.finalText)
                            .textSelection(.enabled)
                    }
                }

                Section {
                    LabeledContent("模式", value: entry.mode == .realtimeWS ? "Realtime" : "HTTP")
                    LabeledContent("模型", value: entry.sttModel)
                    LabeledContent("时长", value: VoiceInputFormatting.compactSeconds(entry.duration))
                }
            }
            .navigationTitle("详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: entry.finalText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
