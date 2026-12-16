// Storage/HistoryStore.swift
// 基于系统 libsqlite3 的轻量本地任务记忆、执行检查点与视觉回放数据库（~/.opendive/history.sqlite，权限 0600）

import Foundation
import SQLite3

/// SQLite3 字符串绑定生命周期辅助标记
private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 本地任务历史与检查点存储器（所有数据库操作严格串行于 dbQueue）
final class HistoryStore: @unchecked Sendable {
    private let dbPath: String
    private let dbQueue = DispatchQueue(label: "com.opendive.sqlite.history", qos: .utility)
    private var db: OpaquePointer?
    private var seqBySession: [String: Int] = [:]

    init(dbPath: String = AppSettings.shared.historyDatabasePath) {
        self.dbPath = dbPath
        dbQueue.sync {
            self.openAndMigrate()
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func openAndMigrate() {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbPath, &handle, flags, nil) == SQLITE_OK, let handle else {
            fputs("[OpenDive] 无法打开 SQLite 历史数据库：\(dbPath)\n", stderr)
            return
        }
        self.db = handle
        // 限制数据库文件仅当前用户可读（0600）
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbPath)

        execSQL("PRAGMA journal_mode = WAL;")
        execSQL("PRAGMA foreign_keys = ON;")

        execSQL("""
            CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY,
                task TEXT NOT NULL,
                mode TEXT NOT NULL,
                provider TEXT NOT NULL,
                status TEXT NOT NULL,
                started_at REAL NOT NULL,
                ended_at REAL,
                summary TEXT
            );
        """)

        execSQL("""
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                seq INTEGER NOT NULL,
                timestamp REAL NOT NULL,
                kind TEXT NOT NULL,
                summary TEXT NOT NULL,
                payload_json TEXT,
                frame_path TEXT,
                FOREIGN KEY(session_id) REFERENCES sessions(id) ON DELETE CASCADE
            );
        """)

        execSQL("CREATE INDEX IF NOT EXISTS idx_events_session_seq ON events(session_id, seq);")
        execSQL("CREATE INDEX IF NOT EXISTS idx_sessions_started ON sessions(started_at DESC);")
    }

    private func execSQL(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// 创建一条新任务会话记录并返回唯一 sessionID
    func beginSession(task: String, mode: String, provider: String) -> String {
        let sessionID = UUID().uuidString
        let now = Date().timeIntervalSince1970
        dbQueue.async {
            guard let db = self.db else { return }
            self.seqBySession[sessionID] = 0
            let sql = "INSERT INTO sessions (id, task, mode, provider, status, started_at) VALUES (?, ?, ?, ?, 'running', ?);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(stmt, 2, task, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(stmt, 3, mode, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(stmt, 4, provider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_double(stmt, 5, now)
                sqlite3_step(stmt)
            }
        }
        return sessionID
    }

    /// 追加一条结构化检查点/事件记录（可用于后续视觉回放）
    func appendEvent(
        sessionID: String,
        kind: String,
        summary: String,
        payloadJSON: String? = nil,
        framePath: String? = nil
    ) {
        let now = Date().timeIntervalSince1970
        dbQueue.async {
            guard let db = self.db else { return }
            let nextSeq = (self.seqBySession[sessionID] ?? 0) + 1
            self.seqBySession[sessionID] = nextSeq

            let sql = "INSERT INTO events (session_id, seq, timestamp, kind, summary, payload_json, frame_path) VALUES (?, ?, ?, ?, ?, ?, ?);"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_int(stmt, 2, Int32(nextSeq))
                sqlite3_bind_double(stmt, 3, now)
                sqlite3_bind_text(stmt, 4, kind, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(stmt, 5, summary, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if let payloadJSON {
                    sqlite3_bind_text(stmt, 6, payloadJSON, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                } else {
                    sqlite3_bind_null(stmt, 6)
                }
                if let framePath {
                    sqlite3_bind_text(stmt, 7, framePath, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                } else {
                    sqlite3_bind_null(stmt, 7)
                }
                sqlite3_step(stmt)
            }
        }
    }

    /// 标记任务会话结束状态与总结
    func finishSession(sessionID: String, status: String, summary: String? = nil) {
        let now = Date().timeIntervalSince1970
        dbQueue.async {
            guard let db = self.db else { return }
            let sql = "UPDATE sessions SET status = ?, ended_at = ?, summary = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, status, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_double(stmt, 2, now)
                if let summary {
                    sqlite3_bind_text(stmt, 3, summary, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                } else {
                    sqlite3_bind_null(stmt, 3)
                }
                sqlite3_bind_text(stmt, 4, sessionID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_step(stmt)
            }
            self.seqBySession.removeValue(forKey: sessionID)
        }
    }

    /// 查询最近任务会话列表（同步返回供 UI 与 MCP 快速消费）
    func listRecentSessions(limit: Int = 30) -> [HistorySessionRecord] {
        dbQueue.sync {
            guard let db = self.db else { return [] }
            let sql = """
                SELECT s.id, s.task, s.mode, s.provider, s.status, s.started_at, s.ended_at, s.summary,
                       (SELECT COUNT(*) FROM events e WHERE e.session_id = s.id) AS ev_cnt
                FROM sessions s
                ORDER BY s.started_at DESC
                LIMIT ?;
            """
            var results: [HistorySessionRecord] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(max(1, min(limit, 200))))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = readText(stmt, 0) ?? ""
                    let task = readText(stmt, 1) ?? ""
                    let mode = readText(stmt, 2) ?? ""
                    let provider = readText(stmt, 3) ?? ""
                    let status = readText(stmt, 4) ?? ""
                    let startedAt = sqlite3_column_double(stmt, 5)
                    let endedAt: TimeInterval? = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
                    let summary = readText(stmt, 7)
                    let evCount = Int(sqlite3_column_int(stmt, 8))
                    results.append(HistorySessionRecord(
                        id: id,
                        task: task,
                        mode: mode,
                        provider: provider,
                        status: status,
                        startedAt: startedAt,
                        endedAt: endedAt,
                        summary: summary,
                        eventCount: evCount
                    ))
                }
            }
            return results
        }
    }

    /// 获取某次会话的完整时间线事件（用于详情查看与轨迹视觉回放）
    func fetchEvents(sessionID: String) -> [HistoryEventRecord] {
        dbQueue.sync {
            guard let db = self.db else { return [] }
            let sql = "SELECT id, session_id, seq, timestamp, kind, summary, payload_json, frame_path FROM events WHERE session_id = ? ORDER BY seq ASC;"
            var results: [HistoryEventRecord] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    results.append(HistoryEventRecord(
                        id: sqlite3_column_int64(stmt, 0),
                        sessionID: readText(stmt, 1) ?? sessionID,
                        seq: Int(sqlite3_column_int(stmt, 2)),
                        timestamp: sqlite3_column_double(stmt, 3),
                        kind: readText(stmt, 4) ?? "",
                        summary: readText(stmt, 5) ?? "",
                        payloadJSON: readText(stmt, 6),
                        framePath: readText(stmt, 7)
                    ))
                }
            }
            return results
        }
    }

    /// 删除单条历史会话及其级联事件
    func deleteSession(sessionID: String) {
        dbQueue.sync {
            guard let db = self.db else { return }
            let sql = "DELETE FROM sessions WHERE id = ?;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, sessionID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_step(stmt)
            }
        }
    }

    /// 清空全部历史记录
    func clearAllHistory() {
        dbQueue.sync {
            execSQL("DELETE FROM events;")
            execSQL("DELETE FROM sessions;")
        }
    }

    private func readText(_ stmt: OpaquePointer?, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col) else {
            return nil
        }
        return String(cString: ptr)
    }
}
