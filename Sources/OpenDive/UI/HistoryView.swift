// UI/HistoryView.swift
// SQLite 任务历史记录与 Overlay 轨迹视觉回放界面

import SwiftUI
import AppKit

struct HistoryView: View {
    @ObservedObject var coordinator: OpenDiveCoordinator

    @State private var sessions: [HistorySessionRecord] = []
    @State private var selectedSessionID: String? = nil
    @State private var events: [HistoryEventRecord] = []

    var body: some View {
        HStack(spacing: 0) {
            // 左侧：历史会话列表
            VStack(spacing: 0) {
                HStack {
                    Text("历史任务（\(sessions.count)）")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button(action: reloadSessions) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help("刷新 SQLite 历史记录")

                    Button(role: .destructive, action: clearAll) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .help("清空全部历史记录")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                Divider()

                if sessions.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 24))
                            .foregroundColor(.secondary)
                        Text("暂无历史记录")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                        Text("运行「闭环演示」或下达任务后会自动写入 SQLite")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(sessions, selection: $selectedSessionID) { s in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(s.task)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(2)
                            HStack(spacing: 6) {
                                Text(s.mode.uppercased())
                                    .font(.system(size: 9.5, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                                Text(statusBadge(s.status))
                                    .font(.system(size: 10))
                                    .foregroundColor(statusColor(s.status))
                                Spacer()
                                Text("\(s.eventCount) 步")
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                            }
                            Text(formatDate(s.startedAt))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 3)
                        .tag(s.id)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(width: 235)

            Divider()

            // 右侧：单次会话事件时间线与一键视觉回放
            VStack(alignment: .leading, spacing: 0) {
                if let sid = selectedSessionID, let current = sessions.first(where: { $0.id == sid }) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(current.task)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            Text("引擎：\(current.provider)")
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(action: { coordinator.replayHistorySession(sessionID: sid) }) {
                            Label("屏幕轨迹回放", systemImage: "play.circle.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(10)

                    Divider()

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(events) { ev in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text("#\(ev.seq)")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundColor(.secondary)
                                        Text(ev.kind)
                                            .font(.system(size: 10, weight: .semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Capsule().fill(kindColor(ev.kind).opacity(0.18)))
                                            .foregroundColor(kindColor(ev.kind))
                                        Spacer()
                                        Text(formatTimeOnly(ev.timestamp))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundColor(.secondary)
                                    }
                                    Text(ev.summary)
                                        .font(.system(size: 11.5))
                                        .textSelection(.enabled)

                                    if let path = ev.framePath, FileManager.default.fileExists(atPath: path),
                                       let img = NSImage(contentsOfFile: path) {
                                        Image(nsImage: img)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .frame(maxHeight: 96)
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
                            }
                        }
                        .padding(10)
                    }
                } else {
                    VStack(spacing: 6) {
                        Text("从左侧选择一条会话查看时间线与回放")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onAppear { reloadSessions() }
        .onChange(of: selectedSessionID) { _, newID in
            if let newID {
                events = coordinator.historyStore.fetchEvents(sessionID: newID)
            } else {
                events = []
            }
        }
    }

    private func reloadSessions() {
        sessions = coordinator.historyStore.listRecentSessions(limit: 50)
        if selectedSessionID == nil, let first = sessions.first {
            selectedSessionID = first.id
        }
        if let sid = selectedSessionID {
            events = coordinator.historyStore.fetchEvents(sessionID: sid)
        }
    }

    private func clearAll() {
        coordinator.historyStore.clearAllHistory()
        selectedSessionID = nil
        events = []
        sessions = []
    }

    private func statusBadge(_ status: String) -> String {
        switch status {
        case "completed": return "已完成"
        case "interrupted": return "已接管"
        case "error": return "异常"
        default: return "运行中"
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "completed": return .green
        case "interrupted": return .orange
        case "error": return .red
        default: return .blue
        }
    }

    private func kindColor(_ kind: String) -> Color {
        switch kind {
        case "action": return .cyan
        case "annotation": return .purple
        case "approval": return .orange
        case "interrupt": return .red
        case "frame": return .green
        default: return .secondary
        }
    }

    private func formatDate(_ ts: TimeInterval) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }

    private func formatTimeOnly(_ ts: TimeInterval) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }
}
