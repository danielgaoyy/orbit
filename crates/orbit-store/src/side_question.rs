//! Isolated SQLite persistence for `/btw` Side Question threads.
//!
//! Stored strictly outside `timeline_events` and FTS5 indexes so side explorations survive
//! reloads, daemon restarts, and multi-device switches without ever polluting primary thread
//! timelines. Keeps `PRAGMA user_version = 6` unchanged via idempotent `CREATE TABLE IF NOT EXISTS`.

use orbit_protocol::{
    ProviderKind, ReasoningEffort, SideQuestionAttachment, SideQuestionContextStrategy,
    SideQuestionEntryRecord, SideQuestionEntryStatus, SideQuestionQuote, SideQuestionStepRecord,
    SideQuestionThreadSnapshot, SideQuestionUsage, SideQuestionWriteBlockNotice,
};
use rusqlite::{Connection, OptionalExtension, Row, params};

use crate::{OrbitStore, StoreError};

/// Default retention window for ephemeral `/btw` threads (7 days).
pub const SIDE_QUESTION_RETENTION_MS: i64 = 7 * 24 * 60 * 60 * 1000;

/// Maximum persisted entries retained per `/btw` side thread.
pub const MAX_ENTRIES_PER_SIDE_THREAD: usize = 64;

/// Idempotent schema bootstrap for `side_question_threads` and `side_question_entries`.
pub(crate) fn migrate_side_question_schema(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS side_question_threads (
            side_thread_id    TEXT PRIMARY KEY,
            scope_key         TEXT NOT NULL UNIQUE,
            parent_agent_id   TEXT,
            cwd               TEXT NOT NULL,
            provider_json     TEXT NOT NULL,
            acp_agent_id      TEXT,
            model             TEXT,
            effort_json       TEXT,
            strategy_json     TEXT NOT NULL DEFAULT '\"context_snapshot\"',
            synced_parent_seq INTEGER NOT NULL DEFAULT 0,
            updated_at_ms     INTEGER NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_side_question_threads_parent
            ON side_question_threads(parent_agent_id);

        CREATE INDEX IF NOT EXISTS idx_side_question_threads_updated
            ON side_question_threads(updated_at_ms DESC);

        CREATE TABLE IF NOT EXISTS side_question_entries (
            entry_id          TEXT PRIMARY KEY,
            side_thread_id    TEXT NOT NULL
                REFERENCES side_question_threads(side_thread_id) ON DELETE CASCADE,
            seq               INTEGER NOT NULL,
            question          TEXT NOT NULL,
            attachments_json  TEXT NOT NULL DEFAULT '[]',
            quotes_json       TEXT NOT NULL DEFAULT '[]',
            answer            TEXT NOT NULL DEFAULT '',
            thinking          TEXT,
            steps_json        TEXT NOT NULL DEFAULT '[]',
            write_blocks_json TEXT NOT NULL DEFAULT '[]',
            status_json       TEXT NOT NULL DEFAULT '\"streaming\"',
            error             TEXT,
            provider_json     TEXT NOT NULL,
            acp_agent_id      TEXT,
            provider_label    TEXT NOT NULL DEFAULT '',
            model             TEXT,
            strategy_json     TEXT NOT NULL DEFAULT '\"context_snapshot\"',
            synced_parent_seq INTEGER NOT NULL DEFAULT 0,
            usage_json        TEXT,
            created_at_ms     INTEGER NOT NULL,
            updated_at_ms     INTEGER NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_side_question_entries_thread_seq
            ON side_question_entries(side_thread_id, seq ASC);
        ",
    )?;
    Ok(())
}

/// Parameters for creating or updating a `/btw` side thread header row.
#[derive(Debug, Clone)]
pub struct UpsertSideQuestionThreadInput<'a> {
    pub side_thread_id: &'a str,
    pub scope_key: &'a str,
    pub parent_agent_id: Option<&'a str>,
    pub cwd: &'a str,
    pub provider: ProviderKind,
    pub acp_agent_id: Option<&'a str>,
    pub model: Option<&'a str>,
    pub effort: Option<ReasoningEffort>,
    pub strategy: SideQuestionContextStrategy,
    pub synced_parent_seq: u64,
    pub updated_at_ms: i64,
}

fn decode_entry_row(row: &Row<'_>) -> rusqlite::Result<SideQuestionEntryRecord> {
    let attachments_json: String = row.get(3)?;
    let quotes_json: String = row.get(4)?;
    let steps_json: String = row.get(7)?;
    let write_blocks_json: String = row.get(8)?;
    let status_json: String = row.get(9)?;
    let provider_json: String = row.get(11)?;
    let strategy_json: String = row.get(15)?;
    let usage_json: Option<String> = row.get(17)?;

    let attachments: Vec<SideQuestionAttachment> =
        serde_json::from_str(&attachments_json).unwrap_or_default();
    let quotes: Vec<SideQuestionQuote> = serde_json::from_str(&quotes_json).unwrap_or_default();
    let steps: Vec<SideQuestionStepRecord> = serde_json::from_str(&steps_json).unwrap_or_default();
    let write_blocks: Vec<SideQuestionWriteBlockNotice> =
        serde_json::from_str(&write_blocks_json).unwrap_or_default();
    let status: SideQuestionEntryStatus =
        serde_json::from_str(&status_json).unwrap_or(SideQuestionEntryStatus::Done);
    let provider: ProviderKind =
        serde_json::from_str(&provider_json).unwrap_or(ProviderKind::ClaudeCode);
    let strategy: SideQuestionContextStrategy =
        serde_json::from_str(&strategy_json).unwrap_or_default();
    let usage: Option<SideQuestionUsage> = usage_json
        .as_deref()
        .and_then(|raw| serde_json::from_str(raw).ok());

    Ok(SideQuestionEntryRecord {
        entry_id: row.get(0)?,
        seq: row.get::<_, i64>(1)?.max(0) as u64,
        question: row.get(2)?,
        attachments,
        quotes,
        answer: row.get(5)?,
        thinking: row.get(6)?,
        steps,
        write_blocks,
        status,
        error: row.get(10)?,
        provider,
        acp_agent_id: row.get(12)?,
        provider_label: row.get(13)?,
        model: row.get(14)?,
        strategy,
        synced_parent_seq: row.get::<_, i64>(16)?.max(0) as u64,
        usage,
        created_at_ms: row.get(18)?,
        updated_at_ms: row.get(19)?,
    })
}

fn side_thread_id_for_scope(conn: &Connection, scope_key: &str) -> rusqlite::Result<String> {
    conn.query_row(
        "SELECT side_thread_id FROM side_question_threads WHERE scope_key = ?1",
        params![scope_key],
        |row| row.get(0),
    )
}

impl OrbitStore {
    /// Resolve a warm thread without loading its entries or decoding their tool steps.
    pub fn get_side_question_thread_id_by_scope(
        &self,
        scope_key: &str,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        Ok(side_thread_id_for_scope(&conn, scope_key).optional()?)
    }

    /// Load the persisted `/btw` side thread (and its ordered entries) for `scope_key`.
    pub fn get_side_question_thread_by_scope(
        &self,
        scope_key: &str,
        parent_latest_seq: u64,
        warm: bool,
    ) -> Result<Option<SideQuestionThreadSnapshot>, StoreError> {
        let conn = self.read_conn()?;
        let header = conn
            .query_row(
                "SELECT side_thread_id, scope_key, parent_agent_id, cwd, provider_json,
                        acp_agent_id, model, effort_json, strategy_json, synced_parent_seq,
                        updated_at_ms
                 FROM side_question_threads
                 WHERE scope_key = ?1",
                params![scope_key],
                |row| {
                    let provider_json: String = row.get(4)?;
                    let effort_json: Option<String> = row.get(7)?;
                    let strategy_json: String = row.get(8)?;
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, Option<String>>(2)?,
                        row.get::<_, String>(3)?,
                        serde_json::from_str::<ProviderKind>(&provider_json)
                            .unwrap_or(ProviderKind::ClaudeCode),
                        row.get::<_, Option<String>>(5)?,
                        row.get::<_, Option<String>>(6)?,
                        effort_json
                            .as_deref()
                            .and_then(|s| serde_json::from_str::<ReasoningEffort>(s).ok()),
                        serde_json::from_str::<SideQuestionContextStrategy>(&strategy_json)
                            .unwrap_or_default(),
                        row.get::<_, i64>(9)?.max(0) as u64,
                        row.get::<_, i64>(10)?,
                    ))
                },
            )
            .optional()?;

        let Some((
            side_thread_id,
            scope_key,
            parent_agent_id,
            cwd,
            provider,
            acp_agent_id,
            model,
            effort,
            strategy,
            synced_parent_seq,
            updated_at_ms,
        )) = header
        else {
            return Ok(None);
        };

        let mut stmt = conn.prepare(
            "SELECT entry_id, seq, question, attachments_json, quotes_json, answer, thinking,
                    steps_json, write_blocks_json, status_json, error, provider_json,
                    acp_agent_id, provider_label, model, strategy_json, synced_parent_seq,
                    usage_json, created_at_ms, updated_at_ms
             FROM side_question_entries
             WHERE side_thread_id = ?1
             ORDER BY seq ASC, created_at_ms ASC",
        )?;
        let rows = stmt.query_map(params![side_thread_id], decode_entry_row)?;
        let mut entries = Vec::new();
        for row in rows {
            entries.push(row?);
        }

        Ok(Some(SideQuestionThreadSnapshot {
            side_thread_id,
            scope_key,
            parent_agent_id,
            cwd,
            provider,
            acp_agent_id,
            model,
            effort,
            strategy,
            synced_parent_seq,
            parent_latest_seq,
            warm,
            entries,
            updated_at_ms,
        }))
    }

    /// Create or update the thread header for `scope_key`, returning the canonical `side_thread_id`.
    pub fn upsert_side_question_thread(
        &self,
        input: UpsertSideQuestionThreadInput<'_>,
    ) -> Result<String, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let provider_json = serde_json::to_string(&input.provider)?;
        let effort_json = input
            .effort
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let strategy_json = serde_json::to_string(&input.strategy)?;

        conn.execute(
            "INSERT INTO side_question_threads (
                side_thread_id, scope_key, parent_agent_id, cwd, provider_json, acp_agent_id,
                model, effort_json, strategy_json, synced_parent_seq, updated_at_ms
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
             ON CONFLICT(scope_key) DO UPDATE SET
                parent_agent_id = excluded.parent_agent_id,
                cwd = excluded.cwd,
                provider_json = excluded.provider_json,
                acp_agent_id = excluded.acp_agent_id,
                model = excluded.model,
                effort_json = excluded.effort_json,
                strategy_json = excluded.strategy_json,
                synced_parent_seq = MAX(side_question_threads.synced_parent_seq, excluded.synced_parent_seq),
                updated_at_ms = excluded.updated_at_ms",
            params![
                input.side_thread_id,
                input.scope_key,
                input.parent_agent_id,
                input.cwd,
                provider_json,
                input.acp_agent_id,
                input.model,
                effort_json,
                strategy_json,
                input.synced_parent_seq as i64,
                input.updated_at_ms,
            ],
        )?;

        Ok(side_thread_id_for_scope(&conn, input.scope_key)?)
    }

    /// Upsert a `/btw` Q&A entry and keep the thread bounded to [`MAX_ENTRIES_PER_SIDE_THREAD`].
    pub fn upsert_side_question_entry(
        &self,
        side_thread_id: &str,
        entry: &SideQuestionEntryRecord,
    ) -> Result<u64, StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let existing_seq: Option<i64> = tx
            .query_row(
                "SELECT seq FROM side_question_entries WHERE entry_id = ?1",
                params![entry.entry_id],
                |row| row.get(0),
            )
            .optional()?;

        let effective_seq = if let Some(seq) = existing_seq {
            seq.max(1) as u64
        } else if entry.seq > 0 {
            entry.seq
        } else {
            let max_seq: i64 = tx.query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM side_question_entries WHERE side_thread_id = ?1",
                params![side_thread_id],
                |row| row.get(0),
            )?;
            (max_seq.max(0) as u64) + 1
        };

        let attachments_json = serde_json::to_string(&entry.attachments)?;
        let quotes_json = serde_json::to_string(&entry.quotes)?;
        let steps_json = serde_json::to_string(&entry.steps)?;
        let write_blocks_json = serde_json::to_string(&entry.write_blocks)?;
        let status_json = serde_json::to_string(&entry.status)?;
        let provider_json = serde_json::to_string(&entry.provider)?;
        let strategy_json = serde_json::to_string(&entry.strategy)?;
        let usage_json = entry
            .usage
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;

        tx.execute(
            "INSERT INTO side_question_entries (
                entry_id, side_thread_id, seq, question, attachments_json, quotes_json,
                answer, thinking, steps_json, write_blocks_json, status_json, error,
                provider_json, acp_agent_id, provider_label, model, strategy_json,
                synced_parent_seq, usage_json, created_at_ms, updated_at_ms
             ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12,
                ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21
             )
             ON CONFLICT(entry_id) DO UPDATE SET
                answer = excluded.answer,
                thinking = excluded.thinking,
                steps_json = excluded.steps_json,
                write_blocks_json = excluded.write_blocks_json,
                status_json = excluded.status_json,
                error = excluded.error,
                provider_json = excluded.provider_json,
                acp_agent_id = excluded.acp_agent_id,
                provider_label = excluded.provider_label,
                model = excluded.model,
                strategy_json = excluded.strategy_json,
                synced_parent_seq = excluded.synced_parent_seq,
                usage_json = excluded.usage_json,
                updated_at_ms = excluded.updated_at_ms",
            params![
                entry.entry_id,
                side_thread_id,
                effective_seq as i64,
                entry.question,
                attachments_json,
                quotes_json,
                entry.answer,
                entry.thinking,
                steps_json,
                write_blocks_json,
                status_json,
                entry.error,
                provider_json,
                entry.acp_agent_id,
                entry.provider_label,
                entry.model,
                strategy_json,
                entry.synced_parent_seq as i64,
                usage_json,
                entry.created_at_ms,
                entry.updated_at_ms,
            ],
        )?;

        tx.execute(
            "UPDATE side_question_threads
             SET updated_at_ms = MAX(updated_at_ms, ?2),
                 synced_parent_seq = MAX(synced_parent_seq, ?3),
                 strategy_json = ?4
             WHERE side_thread_id = ?1",
            params![
                side_thread_id,
                entry.updated_at_ms,
                entry.synced_parent_seq as i64,
                strategy_json,
            ],
        )?;

        tx.execute(
            "DELETE FROM side_question_entries
             WHERE side_thread_id = ?1
               AND entry_id NOT IN (
                 SELECT entry_id FROM side_question_entries
                 WHERE side_thread_id = ?1
                 ORDER BY seq DESC, created_at_ms DESC
                 LIMIT ?2
               )",
            params![side_thread_id, MAX_ENTRIES_PER_SIDE_THREAD as i64],
        )?;

        tx.commit()?;
        Ok(effective_seq)
    }

    /// Delete a `/btw` side thread (and cascade-delete its entries) by scope key.
    pub fn delete_side_question_thread_by_scope(
        &self,
        scope_key: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "DELETE FROM side_question_threads WHERE scope_key = ?1",
            params![scope_key],
        )?;
        Ok(affected > 0)
    }

    /// Prune expired `/btw` side threads older than `cutoff_ms`.
    pub fn prune_expired_side_question_threads(&self, cutoff_ms: i64) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let affected = conn.execute(
            "DELETE FROM side_question_threads WHERE updated_at_ms < ?1",
            params![cutoff_ms],
        )?;
        Ok(affected)
    }
}

#[cfg(test)]
mod tests {
    use orbit_protocol::{
        ProviderKind, SideQuestionContextStrategy, SideQuestionEntryRecord,
        SideQuestionEntryStatus, SideQuestionStepKind, SideQuestionStepRecord,
        SideQuestionStepStatus, canonical_side_question_scope_key,
        canonical_side_question_scope_key_with_thread,
    };

    use super::*;

    #[test]
    fn side_question_thread_roundtrip_and_cascade_cleanup() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let scope = canonical_side_question_scope_key(Some("ag_parent_1"), "/tmp/repo");
        let tid = store
            .upsert_side_question_thread(UpsertSideQuestionThreadInput {
                side_thread_id: "sqt_1",
                scope_key: &scope,
                parent_agent_id: Some("ag_parent_1"),
                cwd: "/tmp/repo",
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                model: Some("claude-sonnet-4-6"),
                effort: None,
                strategy: SideQuestionContextStrategy::NativeFork,
                synced_parent_seq: 12,
                updated_at_ms: 1_700_000_000_000,
            })
            .expect("upsert thread");
        assert_eq!(tid, "sqt_1");

        let entry = SideQuestionEntryRecord {
            entry_id: "sqe_1".into(),
            seq: 0,
            question: "Where is ask_side_question called?".into(),
            attachments: Vec::new(),
            quotes: Vec::new(),
            answer: "It is called from workspace-slice.ts and mobile stores.".into(),
            thinking: Some("Searching callers".into()),
            steps: vec![SideQuestionStepRecord {
                step_id: "st_1".into(),
                kind: SideQuestionStepKind::Search,
                label: "Grep ask_side_question".into(),
                path: Some("apps/desktop/src/state/slices/workspace-slice.ts".into()),
                command: None,
                detail: Some("3 matches".into()),
                status: SideQuestionStepStatus::Completed,
            }],
            write_blocks: Vec::new(),
            status: SideQuestionEntryStatus::Done,
            error: None,
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            provider_label: "Claude Code".into(),
            model: Some("claude-sonnet-4-6".into()),
            strategy: SideQuestionContextStrategy::NativeFork,
            synced_parent_seq: 12,
            usage: None,
            created_at_ms: 1_700_000_000_000,
            updated_at_ms: 1_700_000_001_000,
        };
        let assigned_seq = store
            .upsert_side_question_entry(&tid, &entry)
            .expect("upsert entry");
        assert_eq!(assigned_seq, 1);

        let loaded = store
            .get_side_question_thread_by_scope(&scope, 15, true)
            .expect("load thread")
            .expect("thread exists");
        assert_eq!(loaded.side_thread_id, "sqt_1");
        assert_eq!(loaded.synced_parent_seq, 12);
        assert_eq!(loaded.parent_latest_seq, 15);
        assert!(loaded.warm);
        assert_eq!(loaded.entries.len(), 1);
        assert_eq!(loaded.entries[0].steps.len(), 1);

        assert!(
            store
                .delete_side_question_thread_by_scope(&scope)
                .expect("delete thread")
        );
        assert!(
            store
                .get_side_question_thread_id_by_scope(&scope)
                .expect("lookup after delete")
                .is_none()
        );
        assert!(
            store
                .get_side_question_thread_by_scope(&scope, 15, false)
                .expect("load after delete")
                .is_none()
        );
    }

    #[test]
    fn side_question_multiple_threads_under_same_parent_stay_isolated() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let scope_a = canonical_side_question_scope_key_with_thread(
            Some("ag_parent_1"),
            "/tmp/repo",
            Some("sq_a"),
        );
        let scope_b = canonical_side_question_scope_key_with_thread(
            Some("ag_parent_1"),
            "/tmp/repo",
            Some("sq_b"),
        );

        let tid_a = store
            .upsert_side_question_thread(UpsertSideQuestionThreadInput {
                side_thread_id: "sqt_a",
                scope_key: &scope_a,
                parent_agent_id: Some("ag_parent_1"),
                cwd: "/tmp/repo",
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                model: Some("claude-sonnet-4-6"),
                effort: None,
                strategy: SideQuestionContextStrategy::NativeFork,
                synced_parent_seq: 10,
                updated_at_ms: 1_700_000_000_000,
            })
            .expect("upsert thread A");
        let tid_b = store
            .upsert_side_question_thread(UpsertSideQuestionThreadInput {
                side_thread_id: "sqt_b",
                scope_key: &scope_b,
                parent_agent_id: Some("ag_parent_1"),
                cwd: "/tmp/repo",
                provider: ProviderKind::ClaudeCode,
                acp_agent_id: None,
                model: Some("claude-sonnet-4-6"),
                effort: None,
                strategy: SideQuestionContextStrategy::NativeFork,
                synced_parent_seq: 12,
                updated_at_ms: 1_700_000_000_100,
            })
            .expect("upsert thread B");

        let make_entry = |id: &str, q: &str| SideQuestionEntryRecord {
            entry_id: id.into(),
            seq: 0,
            question: q.into(),
            attachments: Vec::new(),
            quotes: Vec::new(),
            answer: format!("Answer to {q}"),
            thinking: None,
            steps: Vec::new(),
            write_blocks: Vec::new(),
            status: SideQuestionEntryStatus::Done,
            error: None,
            provider: ProviderKind::ClaudeCode,
            acp_agent_id: None,
            provider_label: "Claude Code".into(),
            model: None,
            strategy: SideQuestionContextStrategy::NativeFork,
            synced_parent_seq: 10,
            usage: None,
            created_at_ms: 1_700_000_000_000,
            updated_at_ms: 1_700_000_000_500,
        };
        store
            .upsert_side_question_entry(&tid_a, &make_entry("sqe_a1", "Question A"))
            .expect("entry A");
        store
            .upsert_side_question_entry(&tid_b, &make_entry("sqe_b1", "Question B"))
            .expect("entry B");

        let loaded_a = store
            .get_side_question_thread_by_scope(&scope_a, 15, false)
            .expect("load A")
            .expect("thread A exists");
        let loaded_b = store
            .get_side_question_thread_by_scope(&scope_b, 15, false)
            .expect("load B")
            .expect("thread B exists");

        for (scope, expected) in [(&scope_a, &tid_a), (&scope_b, &tid_b)] {
            assert_eq!(
                store
                    .get_side_question_thread_id_by_scope(scope)
                    .expect("lookup")
                    .as_ref(),
                Some(expected)
            );
        }
        assert_eq!(loaded_a.entries.len(), 1);
        assert_eq!(loaded_a.entries[0].question, "Question A");
        assert_eq!(loaded_b.entries.len(), 1);
        assert_eq!(loaded_b.entries[0].question, "Question B");
    }
}
