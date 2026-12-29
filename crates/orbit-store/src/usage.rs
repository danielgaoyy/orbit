//! SQLite persistence for turn-level token/cost ledger (`usage_ledger`) and observed
//! provider quota snapshots (`quota_samples`).
//!
//! Creates tables and indexes idempotently via `CREATE TABLE IF NOT EXISTS` /
//! `CREATE INDEX IF NOT EXISTS` without bumping `PRAGMA user_version` (keeps `user_version = 6`).

use orbit_protocol::UsageLedgerEntry;
use rusqlite::{Connection, OptionalExtension, Row, params};

use crate::{OrbitStore, StoreError};

/// Retention horizon for `usage_ledger` rows (90 days in milliseconds).
pub const USAGE_LEDGER_RETENTION_MS: i64 = 90 * 24 * 60 * 60 * 1_000;

/// Retention horizon for `quota_samples` rows (14 days in milliseconds).
pub const QUOTA_SAMPLES_RETENTION_MS: i64 = 14 * 24 * 60 * 60 * 1_000;

/// Observed provider quota window sample persisted over time for burn-rate forecasting.
#[derive(Debug, Clone, PartialEq)]
pub struct QuotaSampleRecord {
    pub provider: String,
    pub account_slot_id: Option<String>,
    pub account_fingerprint: Option<String>,
    pub window_label: String,
    pub used_percent: f64,
    pub resets_at_ms: Option<i64>,
    pub sampled_at_ms: i64,
}

/// Persisted latest single-call provider context telemetry for an agent session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AgentContextTelemetry {
    pub prompt_tokens: u64,
    pub context_window_tokens: Option<u64>,
    pub recorded_at_ms: i64,
}

/// Logical provenance of a `usage_ledger` row.
///
/// Only `Primary` rows increment a conversation's `turns` counter; `Subagent` and `AuxModel` rows
/// still roll into session token & cost totals without inflating user turn counts.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum UsageEntryKind {
    #[default]
    Primary,
    Subagent,
    AuxModel,
}

impl UsageEntryKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Primary => "primary",
            Self::Subagent => "subagent",
            Self::AuxModel => "aux_model",
        }
    }

    pub fn from_db_str(raw: Option<&str>) -> Self {
        match raw.map(str::trim) {
            Some("subagent") => Self::Subagent,
            Some("aux_model") => Self::AuxModel,
            _ => Self::Primary,
        }
    }
}

/// Optional per-turn runtime timing & cost provenance metrics stored alongside `usage_ledger`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TurnTimingMetrics {
    pub steps: u32,
    pub model_duration_ms: u64,
    pub tool_duration_ms: u64,
    pub active_generation_ms: u64,
    /// Strictly matched-scope output tokens generated during `active_generation_ms` (zero when
    /// no valid live streaming window was observed).
    pub timed_output_tokens: u64,
    pub ttft_sum_ms: u64,
    pub ttft_samples: u32,
    pub cost_is_official: bool,
    /// True when token counts came from Orbit's character-based fallback estimator rather than
    /// authoritative provider usage telemetry (must not dilute measured cache hit rates).
    pub is_estimated: bool,
    /// Cache hit percentage (`0..=100`) for the latest single LLM inference call in this turn.
    pub last_call_cache_hit_pct: Option<u8>,
    /// Number of genuine prefix cache resets observed during this turn.
    pub cache_reset_count: u32,
    pub entry_kind: UsageEntryKind,
    /// Optional logical turn identifier for idempotent primary-turn deduplication.
    pub turn_id: Option<String>,
}

/// Aggregated session usage & timing totals loaded from `usage_ledger` without bumping schema version.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SessionTelemetryTotals {
    pub usage: orbit_protocol::SessionUsage,
    pub steps: u64,
    pub model_duration_ms: u64,
    pub tool_duration_ms: u64,
    pub active_generation_ms: u64,
    pub ttft_sum_ms: u64,
    pub ttft_samples: u64,
    /// Output token sum limited to rows with `active_generation_ms > 0` so legacy untimed rows never skew TPS.
    pub timed_output_tokens: u64,
    pub cost_is_official: bool,
    /// Uncached input token sum strictly over measured (`!is_estimated`, non-empty-abort) rows.
    pub cache_measured_input_tokens: u64,
    /// Cache read token sum strictly over measured rows.
    pub cache_measured_read_tokens: u64,
    /// Cache write token sum strictly over measured rows.
    pub cache_measured_write_tokens: u64,
    /// Cumulative genuine prefix cache resets observed across the session.
    pub cache_reset_count: u64,
    /// Latest measured primary turn's single-call (or turn-level) cache hit percentage (`0..=100`).
    pub latest_measured_cache_hit_pct: Option<u8>,
}

/// Idempotent schema bootstrap for `usage_ledger` and `quota_samples`.
///
/// Intentionally does NOT alter `PRAGMA user_version`.
pub(crate) fn migrate_usage_schema(conn: &Connection) -> Result<(), StoreError> {
    conn.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS usage_ledger (
            id                   TEXT PRIMARY KEY,
            agent_id             TEXT NOT NULL,
            workspace_cwd        TEXT NOT NULL,
            provider             TEXT NOT NULL,
            account_slot_id      TEXT,
            model                TEXT NOT NULL,
            input_tokens         INTEGER NOT NULL DEFAULT 0,
            output_tokens        INTEGER NOT NULL DEFAULT 0,
            cache_read_tokens    INTEGER NOT NULL DEFAULT 0,
            cache_write_tokens   INTEGER NOT NULL DEFAULT 0,
            estimated_cost_usd   REAL NOT NULL DEFAULT 0.0,
            cache_savings_usd    REAL NOT NULL DEFAULT 0.0,
            recorded_at_ms       INTEGER NOT NULL,
            steps                INTEGER NOT NULL DEFAULT 0,
            model_duration_ms    INTEGER NOT NULL DEFAULT 0,
            tool_duration_ms     INTEGER NOT NULL DEFAULT 0,
            active_generation_ms INTEGER NOT NULL DEFAULT 0,
            timed_output_tokens  INTEGER NOT NULL DEFAULT 0,
            ttft_sum_ms          INTEGER NOT NULL DEFAULT 0,
            ttft_samples         INTEGER NOT NULL DEFAULT 0,
            cost_is_official     INTEGER NOT NULL DEFAULT 0,
            is_estimated         INTEGER NOT NULL DEFAULT 0,
            last_call_cache_hit_pct INTEGER,
            cache_reset_count    INTEGER NOT NULL DEFAULT 0,
            entry_kind           TEXT NOT NULL DEFAULT 'primary',
            turn_id              TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_usage_ledger_recorded_at
            ON usage_ledger(recorded_at_ms DESC);

        CREATE INDEX IF NOT EXISTS idx_usage_ledger_agent
            ON usage_ledger(agent_id, recorded_at_ms DESC);

        CREATE INDEX IF NOT EXISTS idx_usage_ledger_provider_model
            ON usage_ledger(provider, model);

        CREATE TABLE IF NOT EXISTS quota_samples (
            id                  INTEGER PRIMARY KEY AUTOINCREMENT,
            provider            TEXT NOT NULL,
            account_slot_id     TEXT,
            account_fingerprint TEXT,
            window_label        TEXT NOT NULL,
            used_percent        REAL NOT NULL,
            resets_at_ms        INTEGER,
            sampled_at_ms       INTEGER NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_quota_samples_series
            ON quota_samples(provider, window_label, sampled_at_ms DESC);

        CREATE INDEX IF NOT EXISTS idx_quota_samples_sampled_at
            ON quota_samples(sampled_at_ms DESC);

        CREATE TABLE IF NOT EXISTS agent_context_telemetry (
            agent_id              TEXT PRIMARY KEY,
            prompt_tokens         INTEGER NOT NULL,
            context_window_tokens INTEGER,
            recorded_at_ms        INTEGER NOT NULL
        );
        ",
    )?;
    ensure_column_exists(conn, "usage_ledger", "account_slot_id", "TEXT")?;
    ensure_column_exists(conn, "usage_ledger", "steps", "INTEGER NOT NULL DEFAULT 0")?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "model_duration_ms",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "tool_duration_ms",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "active_generation_ms",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "ttft_sum_ms",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "ttft_samples",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "cost_is_official",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "is_estimated",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(conn, "usage_ledger", "last_call_cache_hit_pct", "INTEGER")?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "cache_reset_count",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "timed_output_tokens",
        "INTEGER NOT NULL DEFAULT 0",
    )?;
    ensure_column_exists(
        conn,
        "usage_ledger",
        "entry_kind",
        "TEXT NOT NULL DEFAULT 'primary'",
    )?;
    ensure_column_exists(conn, "usage_ledger", "turn_id", "TEXT")?;
    ensure_column_exists(conn, "quota_samples", "account_slot_id", "TEXT")?;
    ensure_column_exists(conn, "quota_samples", "account_fingerprint", "TEXT")?;
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_quota_samples_slot_series
            ON quota_samples(provider, account_slot_id, window_label, sampled_at_ms DESC);
         CREATE INDEX IF NOT EXISTS idx_usage_ledger_agent_turn
            ON usage_ledger(agent_id, turn_id, entry_kind);",
    )?;
    Ok(())
}

fn ensure_column_exists(
    conn: &Connection,
    table: &str,
    col: &str,
    col_type: &str,
) -> Result<(), StoreError> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let mut present = false;
    let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
    for name in rows {
        if name? == col {
            present = true;
            break;
        }
    }
    if !present {
        conn.execute(
            &format!("ALTER TABLE {table} ADD COLUMN {col} {col_type}"),
            [],
        )?;
    }
    Ok(())
}

fn map_usage_ledger_row(row: &Row<'_>) -> rusqlite::Result<UsageLedgerEntry> {
    let input_i64: i64 = row.get(6)?;
    let output_i64: i64 = row.get(7)?;
    let cache_read_i64: i64 = row.get(8)?;
    let cache_write_i64: i64 = row.get(9)?;
    Ok(UsageLedgerEntry {
        id: row.get(0)?,
        agent_id: row.get(1)?,
        workspace_cwd: row.get(2)?,
        provider: row.get(3)?,
        account_slot_id: row.get(4)?,
        model: row.get(5)?,
        input_tokens: input_i64.max(0) as u64,
        output_tokens: output_i64.max(0) as u64,
        cache_read_tokens: cache_read_i64.max(0) as u64,
        cache_write_tokens: cache_write_i64.max(0) as u64,
        estimated_cost_usd: row.get(10)?,
        cache_savings_usd: row.get(11)?,
        recorded_at_ms: row.get(12)?,
    })
}

fn map_quota_sample_row(row: &Row<'_>) -> rusqlite::Result<QuotaSampleRecord> {
    Ok(QuotaSampleRecord {
        provider: row.get(0)?,
        account_slot_id: row.get(1)?,
        account_fingerprint: row.get(2)?,
        window_label: row.get(3)?,
        used_percent: row.get(4)?,
        resets_at_ms: row.get(5)?,
        sampled_at_ms: row.get(6)?,
    })
}

fn sanitize_non_negative_f64(value: f64) -> f64 {
    if value.is_finite() && value >= 0.0 {
        value
    } else {
        0.0
    }
}

impl OrbitStore {
    /// Persist a turn-level token & cost ledger row and prune rows older than 90 days.
    pub fn claim_budget_alert(
        &self,
        period: &str,
        start: i64,
        end: i64,
        budget: f64,
    ) -> Result<bool, StoreError> {
        if !budget.is_finite() || budget <= 0. {
            return Ok(false);
        }
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        Ok(conn.execute("INSERT OR IGNORE INTO spend_budget_alerts(period) SELECT ?1 WHERE (SELECT COALESCE(SUM(estimated_cost_usd),0) FROM usage_ledger WHERE recorded_at_ms>=?2 AND recorded_at_ms<?3)>=?4",params![period,start,end,budget])?>0)
    }

    pub fn record_usage_entry(&self, entry: &UsageLedgerEntry) -> Result<(), StoreError> {
        self.record_usage_entry_with_metrics(entry, None)
    }

    pub fn record_usage_entry_with_metrics(
        &self,
        entry: &UsageLedgerEntry,
        metrics: Option<&TurnTimingMetrics>,
    ) -> Result<(), StoreError> {
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let estimated_cost_usd = sanitize_non_negative_f64(entry.estimated_cost_usd);
        let cache_savings_usd = sanitize_non_negative_f64(entry.cache_savings_usd);
        let m = metrics.cloned().unwrap_or_default();
        let entry_kind_str = m.entry_kind.as_str();
        let normalized_turn_id = m
            .turn_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        // Idempotent primary-turn deduplication: if an estimated fallback row was already written
        // for the same logical `(agent_id, turn_id)`, replace it atomically instead of double-counting.
        if m.entry_kind == UsageEntryKind::Primary
            && let Some(tid) = normalized_turn_id
        {
            tx.execute(
                "DELETE FROM usage_ledger
                 WHERE agent_id = ?1
                   AND turn_id = ?2
                   AND COALESCE(entry_kind, 'primary') = 'primary'",
                params![entry.agent_id, tid],
            )?;
        }
        tx.execute(
            "INSERT OR REPLACE INTO usage_ledger (
                id, agent_id, workspace_cwd, provider, account_slot_id, model,
                input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                estimated_cost_usd, cache_savings_usd, recorded_at_ms,
                steps, model_duration_ms, tool_duration_ms, active_generation_ms,
                timed_output_tokens, ttft_sum_ms, ttft_samples, cost_is_official,
                is_estimated, last_call_cache_hit_pct, cache_reset_count,
                entry_kind, turn_id
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26)",
            params![
                entry.id,
                entry.agent_id,
                entry.workspace_cwd,
                entry.provider,
                entry.account_slot_id,
                entry.model,
                entry.input_tokens.min(i64::MAX as u64) as i64,
                entry.output_tokens.min(i64::MAX as u64) as i64,
                entry.cache_read_tokens.min(i64::MAX as u64) as i64,
                entry.cache_write_tokens.min(i64::MAX as u64) as i64,
                estimated_cost_usd,
                cache_savings_usd,
                entry.recorded_at_ms,
                i64::from(m.steps),
                m.model_duration_ms.min(i64::MAX as u64) as i64,
                m.tool_duration_ms.min(i64::MAX as u64) as i64,
                m.active_generation_ms.min(i64::MAX as u64) as i64,
                m.timed_output_tokens.min(i64::MAX as u64) as i64,
                m.ttft_sum_ms.min(i64::MAX as u64) as i64,
                i64::from(m.ttft_samples),
                i64::from(u8::from(m.cost_is_official)),
                i64::from(u8::from(m.is_estimated)),
                m.last_call_cache_hit_pct.map(|p| i64::from(p.min(100))),
                i64::from(m.cache_reset_count),
                entry_kind_str,
                normalized_turn_id,
            ],
        )?;
        let prune_before = entry
            .recorded_at_ms
            .saturating_sub(USAGE_LEDGER_RETENTION_MS);
        tx.execute(
            "DELETE FROM usage_ledger WHERE recorded_at_ms < ?1",
            params![prune_before],
        )?;
        tx.commit()?;
        self.usage_write_rev
            .fetch_add(1, std::sync::atomic::Ordering::Release);
        Ok(())
    }

    /// Return all `usage_ledger` entries with `recorded_at_ms >= since_ms` ordered chronologically.
    pub fn list_usage_entries_since(
        &self,
        since_ms: i64,
    ) -> Result<Vec<UsageLedgerEntry>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT id, agent_id, workspace_cwd, provider, account_slot_id, model,
                    input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                    estimated_cost_usd, cache_savings_usd, recorded_at_ms
             FROM usage_ledger
             WHERE recorded_at_ms >= ?1
             ORDER BY recorded_at_ms ASC, id ASC",
        )?;
        let rows = stmt.query_map(params![since_ms], map_usage_ledger_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    /// Return aggregated per-session usage totals for `agent_id` (`turns` counts primary turns only).
    pub fn session_usage(
        &self,
        agent_id: &str,
    ) -> Result<orbit_protocol::SessionUsage, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.query_row("SELECT COALESCE(SUM(CASE WHEN COALESCE(entry_kind,'primary')='primary' THEN 1 ELSE 0 END),0),COALESCE(SUM(input_tokens),0),COALESCE(SUM(output_tokens),0),COALESCE(SUM(cache_read_tokens),0),COALESCE(SUM(cache_write_tokens),0),TOTAL(estimated_cost_usd),TOTAL(cache_savings_usd) FROM usage_ledger WHERE agent_id=?1",[agent_id],|r| Ok(orbit_protocol::SessionUsage{agent_id:agent_id.into(),turns:r.get(0)?,input_tokens:r.get(1)?,output_tokens:r.get(2)?,cache_read_tokens:r.get(3)?,cache_write_tokens:r.get(4)?,estimated_cost_usd:r.get(5)?,cache_savings_usd:r.get(6)?}))?)
    }

    /// Return aggregated session usage + persisted runtime timing metrics for `agent_id`.
    ///
    /// Both `active_generation_ms` and `timed_output_tokens` only aggregate rows with
    /// `active_generation_ms >= 250 AND timed_output_tokens > 0` so sub-threshold fragments and
    /// legacy pre-fix rows (whose `timed_output_tokens` defaulted to 0) never skew session TPS.
    pub fn session_telemetry_totals(
        &self,
        agent_id: &str,
    ) -> Result<SessionTelemetryTotals, StoreError> {
        self.session_telemetry_totals_with_rev(agent_id)
            .map(|(totals, _)| totals)
    }

    /// Return aggregated session usage + persisted runtime timing metrics along with a linearizable
    /// `usage_ledger` write revision so async daemon cache updates never overwrite newer totals.
    pub fn session_telemetry_totals_with_rev(
        &self,
        agent_id: &str,
    ) -> Result<(SessionTelemetryTotals, u64), StoreError> {
        let rev = self
            .usage_write_rev
            .load(std::sync::atomic::Ordering::Acquire);
        let conn = self.read_conn()?;
        // SQL predicate identifying rows with authoritative provider token telemetry (excluding
        // explicit `is_estimated = 1` fallbacks and pre-migration zero-output empty-abort rows).
        const MEASURED_PRED: &str = "is_estimated = 0 AND NOT (output_tokens = 0 AND cache_read_tokens = 0 AND cache_write_tokens = 0 AND model_duration_ms = 0 AND tool_duration_ms = 0 AND ttft_samples = 0)";
        let query = format!(
            "SELECT COALESCE(SUM(CASE WHEN COALESCE(entry_kind, 'primary') = 'primary' THEN 1 ELSE 0 END), 0),
                    COALESCE(SUM(input_tokens),0),
                    COALESCE(SUM(output_tokens),0),
                    COALESCE(SUM(cache_read_tokens),0),
                    COALESCE(SUM(cache_write_tokens),0),
                    TOTAL(estimated_cost_usd),
                    TOTAL(cache_savings_usd),
                    COALESCE(SUM(steps),0),
                    COALESCE(SUM(model_duration_ms),0),
                    COALESCE(SUM(tool_duration_ms),0),
                    COALESCE(SUM(CASE WHEN active_generation_ms >= 250 AND timed_output_tokens > 0 THEN active_generation_ms ELSE 0 END),0),
                    COALESCE(SUM(ttft_sum_ms),0),
                    COALESCE(SUM(ttft_samples),0),
                    COALESCE(SUM(CASE WHEN active_generation_ms >= 250 AND timed_output_tokens > 0 THEN timed_output_tokens ELSE 0 END),0),
                    COALESCE(SUM(CASE WHEN estimated_cost_usd > 0 AND cost_is_official = 1 THEN 1 ELSE 0 END),0),
                    COALESCE(SUM(CASE WHEN estimated_cost_usd > 0 AND cost_is_official = 0 THEN 1 ELSE 0 END),0),
                    COALESCE(SUM(CASE WHEN {MEASURED_PRED} THEN input_tokens ELSE 0 END),0),
                    COALESCE(SUM(CASE WHEN {MEASURED_PRED} THEN cache_read_tokens ELSE 0 END),0),
                    COALESCE(SUM(CASE WHEN {MEASURED_PRED} THEN cache_write_tokens ELSE 0 END),0),
                    COALESCE(SUM(cache_reset_count),0)
             FROM usage_ledger
             WHERE agent_id = ?1"
        );
        let mut totals = conn.query_row(&query, [agent_id], |r| {
            let official_paid: i64 = r.get(14)?;
            let estimated_paid: i64 = r.get(15)?;
            Ok(SessionTelemetryTotals {
                usage: orbit_protocol::SessionUsage {
                    agent_id: agent_id.into(),
                    turns: r.get::<_, i64>(0)?.max(0) as u64,
                    input_tokens: r.get::<_, i64>(1)?.max(0) as u64,
                    output_tokens: r.get::<_, i64>(2)?.max(0) as u64,
                    cache_read_tokens: r.get::<_, i64>(3)?.max(0) as u64,
                    cache_write_tokens: r.get::<_, i64>(4)?.max(0) as u64,
                    estimated_cost_usd: r.get(5)?,
                    cache_savings_usd: r.get(6)?,
                },
                steps: r.get::<_, i64>(7)?.max(0) as u64,
                model_duration_ms: r.get::<_, i64>(8)?.max(0) as u64,
                tool_duration_ms: r.get::<_, i64>(9)?.max(0) as u64,
                active_generation_ms: r.get::<_, i64>(10)?.max(0) as u64,
                ttft_sum_ms: r.get::<_, i64>(11)?.max(0) as u64,
                ttft_samples: r.get::<_, i64>(12)?.max(0) as u64,
                timed_output_tokens: r.get::<_, i64>(13)?.max(0) as u64,
                cost_is_official: official_paid > 0 && estimated_paid == 0,
                cache_measured_input_tokens: r.get::<_, i64>(16)?.max(0) as u64,
                cache_measured_read_tokens: r.get::<_, i64>(17)?.max(0) as u64,
                cache_measured_write_tokens: r.get::<_, i64>(18)?.max(0) as u64,
                cache_reset_count: r.get::<_, i64>(19)?.max(0) as u64,
                latest_measured_cache_hit_pct: None,
            })
        })?;
        let latest_query = format!(
            "SELECT last_call_cache_hit_pct, input_tokens, cache_read_tokens, cache_write_tokens
             FROM usage_ledger
             WHERE agent_id = ?1 AND {MEASURED_PRED}
             ORDER BY CASE WHEN COALESCE(entry_kind, 'primary') = 'primary' THEN 0 ELSE 1 END ASC,
                      recorded_at_ms DESC, id DESC
             LIMIT 1"
        );
        totals.latest_measured_cache_hit_pct = conn
            .query_row(&latest_query, [agent_id], |r| {
                let explicit: Option<i64> = r.get(0)?;
                let inp = r.get::<_, i64>(1)?.max(0) as u64;
                let cr = r.get::<_, i64>(2)?.max(0) as u64;
                let cw = r.get::<_, i64>(3)?.max(0) as u64;
                Ok(explicit
                    .map(|p| p.clamp(0, 100) as u8)
                    .or_else(|| orbit_protocol::compute_cache_hit_pct(inp, cr, cw)))
            })
            .optional()?
            .flatten();
        Ok((totals, rev))
    }

    pub fn latest_usage_entry_for_agent(
        &self,
        agent_id: &str,
    ) -> Result<Option<UsageLedgerEntry>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT id, agent_id, workspace_cwd, provider, account_slot_id, model,
                    input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                    estimated_cost_usd, cache_savings_usd, recorded_at_ms
             FROM usage_ledger
             WHERE agent_id = ?1
             ORDER BY recorded_at_ms DESC, id DESC
             LIMIT 1",
            params![agent_id],
            map_usage_ledger_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn latest_usage_entry_with_metrics_for_agent(
        &self,
        agent_id: &str,
    ) -> Result<Option<(UsageLedgerEntry, TurnTimingMetrics)>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT id, agent_id, workspace_cwd, provider, account_slot_id, model,
                    input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                    estimated_cost_usd, cache_savings_usd, recorded_at_ms,
                    steps, model_duration_ms, tool_duration_ms, active_generation_ms,
                    timed_output_tokens, ttft_sum_ms, ttft_samples, cost_is_official,
                    is_estimated, last_call_cache_hit_pct, cache_reset_count,
                    entry_kind, turn_id
             FROM usage_ledger
             WHERE agent_id = ?1
             ORDER BY CASE WHEN COALESCE(entry_kind, 'primary') = 'primary' THEN 0 ELSE 1 END ASC,
                      recorded_at_ms DESC, id DESC
             LIMIT 1",
            params![agent_id],
            |row| {
                let entry = map_usage_ledger_row(row)?;
                let steps_i64: i64 = row.get(13)?;
                let model_dur_i64: i64 = row.get(14)?;
                let tool_dur_i64: i64 = row.get(15)?;
                let active_gen_i64: i64 = row.get(16)?;
                let timed_out_i64: i64 = row.get(17)?;
                let ttft_sum_i64: i64 = row.get(18)?;
                let ttft_samples_i64: i64 = row.get(19)?;
                let cost_is_official_i64: i64 = row.get(20)?;
                let is_estimated_i64: i64 = row.get(21)?;
                let last_call_cache_hit_opt: Option<i64> = row.get(22)?;
                let cache_reset_i64: i64 = row.get(23)?;
                let entry_kind_raw: Option<String> = row.get(24)?;
                let turn_id: Option<String> = row.get(25)?;
                Ok((
                    entry,
                    TurnTimingMetrics {
                        steps: steps_i64.max(0).min(i64::from(u32::MAX)) as u32,
                        model_duration_ms: model_dur_i64.max(0) as u64,
                        tool_duration_ms: tool_dur_i64.max(0) as u64,
                        active_generation_ms: active_gen_i64.max(0) as u64,
                        timed_output_tokens: timed_out_i64.max(0) as u64,
                        ttft_sum_ms: ttft_sum_i64.max(0) as u64,
                        ttft_samples: ttft_samples_i64.max(0).min(i64::from(u32::MAX)) as u32,
                        cost_is_official: cost_is_official_i64 != 0,
                        is_estimated: is_estimated_i64 != 0,
                        last_call_cache_hit_pct: last_call_cache_hit_opt
                            .map(|p| p.clamp(0, 100) as u8),
                        cache_reset_count: cache_reset_i64.max(0).min(i64::from(u32::MAX)) as u32,
                        entry_kind: UsageEntryKind::from_db_str(entry_kind_raw.as_deref()),
                        turn_id,
                    },
                ))
            },
        )
        .optional()
        .map_err(Into::into)
    }

    /// Persist a batch of observed provider quota samples and prune samples older than 14 days.
    pub fn record_quota_samples(&self, samples: &[QuotaSampleRecord]) -> Result<(), StoreError> {
        if samples.is_empty() {
            return Ok(());
        }
        let mut conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut max_ts = 0i64;
        for sample in samples {
            if !sample.used_percent.is_finite() {
                continue;
            }
            max_ts = max_ts.max(sample.sampled_at_ms);
            tx.execute(
                "INSERT INTO quota_samples (
                    provider, account_slot_id, account_fingerprint, window_label, used_percent, resets_at_ms, sampled_at_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    sample.provider,
                    sample.account_slot_id,
                    sample.account_fingerprint,
                    sample.window_label,
                    sample.used_percent.clamp(0.0, 100.0),
                    sample.resets_at_ms,
                    sample.sampled_at_ms,
                ],
            )?;
        }
        if max_ts > 0 {
            let prune_before = max_ts.saturating_sub(QUOTA_SAMPLES_RETENTION_MS);
            tx.execute(
                "DELETE FROM quota_samples WHERE sampled_at_ms < ?1",
                params![prune_before],
            )?;
        }
        tx.commit()?;
        self.usage_write_rev
            .fetch_add(1, std::sync::atomic::Ordering::Release);
        Ok(())
    }

    /// Return all quota samples with `sampled_at_ms >= since_ms`, ordered chronologically.
    pub fn list_recent_quota_samples(
        &self,
        since_ms: i64,
    ) -> Result<Vec<QuotaSampleRecord>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT provider, account_slot_id, account_fingerprint, window_label, used_percent, resets_at_ms, sampled_at_ms
             FROM quota_samples
             WHERE sampled_at_ms >= ?1
             ORDER BY sampled_at_ms ASC, id ASC",
        )?;
        let rows = stmt.query_map(params![since_ms], map_quota_sample_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    /// Delete default-slot (`account_slot_id IS NULL`) quota samples for `provider` while
    /// preserving any explicitly configured multi-account slot series.
    pub fn clear_default_slot_quota_samples(&self, provider: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let deleted = conn.execute(
            "DELETE FROM quota_samples WHERE provider = ?1 AND account_slot_id IS NULL",
            params![provider],
        )?;
        Ok(deleted)
    }

    /// Persist latest single-call provider context telemetry for `agent_id` so context occupancy
    /// survives daemon restarts without regressing to character estimates.
    pub fn upsert_agent_context_telemetry(
        &self,
        agent_id: &str,
        telemetry: AgentContextTelemetry,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock().map_err(|_| StoreError::LockPoisoned)?;
        let window_i64 = telemetry
            .context_window_tokens
            .filter(|&w| w > 0)
            .map(|w| w.min(i64::MAX as u64) as i64);
        conn.execute(
            "INSERT INTO agent_context_telemetry (
                agent_id, prompt_tokens, context_window_tokens, recorded_at_ms
             ) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(agent_id) DO UPDATE SET
                prompt_tokens = excluded.prompt_tokens,
                context_window_tokens = COALESCE(excluded.context_window_tokens, agent_context_telemetry.context_window_tokens),
                recorded_at_ms = excluded.recorded_at_ms",
            params![
                agent_id,
                telemetry.prompt_tokens.min(i64::MAX as u64) as i64,
                window_i64,
                telemetry.recorded_at_ms,
            ],
        )?;
        Ok(())
    }

    /// Retrieve persisted latest single-call provider context telemetry for `agent_id`.
    pub fn get_agent_context_telemetry(
        &self,
        agent_id: &str,
    ) -> Result<Option<AgentContextTelemetry>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            "SELECT prompt_tokens, context_window_tokens, recorded_at_ms
             FROM agent_context_telemetry
             WHERE agent_id = ?1",
            params![agent_id],
            |row| {
                let prompt_i64: i64 = row.get(0)?;
                let window_opt: Option<i64> = row.get(1)?;
                let recorded_at_ms: i64 = row.get(2)?;
                Ok(AgentContextTelemetry {
                    prompt_tokens: prompt_i64.max(0) as u64,
                    context_window_tokens: window_opt.filter(|&w| w > 0).map(|w| w as u64),
                    recorded_at_ms,
                })
            },
        )
        .optional()
        .map_err(Into::into)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usage_migration_preserves_user_version_6() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let conn = store.conn.lock().expect("lock");
        let user_ver: i64 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .expect("query user_version");
        assert_eq!(user_ver, 6);
    }

    #[test]
    fn usage_ledger_persistence_and_90_day_retention() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now_ms: i64 = 1_760_000_000_000;
        let stale_ms = now_ms - USAGE_LEDGER_RETENTION_MS - 10_000;

        let old_entry = UsageLedgerEntry {
            id: "u_old".into(),
            agent_id: "ag_1".into(),
            workspace_cwd: "/repo/a".into(),
            provider: "claude_code".into(),
            account_slot_id: Some("slot_1".into()),
            model: "claude-sonnet-4-5".into(),
            input_tokens: 1_000,
            output_tokens: 500,
            cache_read_tokens: 2_000,
            cache_write_tokens: 100,
            estimated_cost_usd: 0.0114,
            cache_savings_usd: 0.0054,
            recorded_at_ms: stale_ms,
        };
        store
            .record_usage_entry(&old_entry)
            .expect("record old entry");

        let fresh_entry = UsageLedgerEntry {
            id: "u_fresh".into(),
            agent_id: "ag_1".into(),
            workspace_cwd: "/repo/a".into(),
            provider: "claude_code".into(),
            account_slot_id: Some("slot_2".into()),
            model: "claude-opus-4-6".into(),
            input_tokens: 10_000,
            output_tokens: 2_500,
            cache_read_tokens: 40_000,
            cache_write_tokens: 1_000,
            estimated_cost_usd: 0.41625,
            cache_savings_usd: 0.54,
            recorded_at_ms: now_ms,
        };
        store
            .record_usage_entry(&fresh_entry)
            .expect("record fresh entry");

        let rows = store
            .list_usage_entries_since(0)
            .expect("list usage entries");
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].id, "u_fresh");
        assert_eq!(rows[0].input_tokens, 10_000);
        assert_eq!(rows[0].cache_read_tokens, 40_000);

        let latest = store
            .latest_usage_entry_for_agent("ag_1")
            .expect("latest")
            .expect("present");
        assert_eq!(latest.id, "u_fresh");
    }

    #[test]
    fn quota_samples_persistence_and_pruning() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now_ms: i64 = 1_760_000_000_000;
        let stale_ms = now_ms - QUOTA_SAMPLES_RETENTION_MS - 5_000;

        store
            .record_quota_samples(&[
                QuotaSampleRecord {
                    provider: "claude_code".into(),
                    account_slot_id: Some("slot_1".into()),
                    account_fingerprint: Some("fp_slot_1".into()),
                    window_label: "5h window".into(),
                    used_percent: 10.0,
                    resets_at_ms: Some(stale_ms + 3_600_000),
                    sampled_at_ms: stale_ms,
                },
                QuotaSampleRecord {
                    provider: "claude_code".into(),
                    account_slot_id: Some("slot_2".into()),
                    account_fingerprint: Some("fp_slot_2".into()),
                    window_label: "5h window".into(),
                    used_percent: 32.5,
                    resets_at_ms: Some(now_ms + 3 * 3_600_000),
                    sampled_at_ms: now_ms - 1_800_000,
                },
                QuotaSampleRecord {
                    provider: "claude_code".into(),
                    account_slot_id: Some("slot_2".into()),
                    account_fingerprint: Some("fp_slot_2".into()),
                    window_label: "5h window".into(),
                    used_percent: 45.0,
                    resets_at_ms: Some(now_ms + 3 * 3_600_000),
                    sampled_at_ms: now_ms,
                },
            ])
            .expect("record quota samples");

        let samples = store
            .list_recent_quota_samples(0)
            .expect("list quota samples");
        assert_eq!(samples.len(), 2);
        assert_eq!(samples[0].used_percent, 32.5);
        assert_eq!(samples[0].account_fingerprint.as_deref(), Some("fp_slot_2"));
        assert_eq!(samples[1].used_percent, 45.0);
    }

    #[test]
    fn clear_default_slot_quota_samples_preserves_named_slots() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now_ms: i64 = 1_760_000_000_000;
        store
            .record_quota_samples(&[
                QuotaSampleRecord {
                    provider: "antigravity".into(),
                    account_slot_id: None,
                    account_fingerprint: Some("fp_old".into()),
                    window_label: "5h".into(),
                    used_percent: 80.0,
                    resets_at_ms: Some(now_ms + 3_600_000),
                    sampled_at_ms: now_ms - 60_000,
                },
                QuotaSampleRecord {
                    provider: "antigravity".into(),
                    account_slot_id: Some("slot_1".into()),
                    account_fingerprint: Some("fp_slot".into()),
                    window_label: "5h".into(),
                    used_percent: 25.0,
                    resets_at_ms: Some(now_ms + 3_600_000),
                    sampled_at_ms: now_ms,
                },
            ])
            .expect("seed samples");

        let removed = store
            .clear_default_slot_quota_samples("antigravity")
            .expect("clear default slot");
        assert_eq!(removed, 1);

        let remaining = store.list_recent_quota_samples(0).expect("list remaining");
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].account_slot_id.as_deref(), Some("slot_1"));
    }

    #[test]
    fn agent_context_telemetry_persists_prompt_and_window_across_reads() {
        let store = OrbitStore::open_in_memory().expect("open store");
        assert_eq!(
            store
                .get_agent_context_telemetry("ag_missing")
                .expect("query missing"),
            None
        );

        let rec = AgentContextTelemetry {
            prompt_tokens: 48_500,
            context_window_tokens: Some(1_000_000),
            recorded_at_ms: 1_760_000_123_000,
        };
        store
            .upsert_agent_context_telemetry("ag_ctx", rec)
            .expect("upsert telemetry");
        assert_eq!(
            store
                .get_agent_context_telemetry("ag_ctx")
                .expect("read telemetry"),
            Some(rec)
        );
    }

    #[test]
    fn usage_metrics_aggregate_timed_vs_legacy_and_official_cost() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now_ms: i64 = 1_760_000_000_000;

        // Legacy untimed row (`active_generation_ms = 0`, `cost_is_official = 0`)
        store
            .record_usage_entry(&UsageLedgerEntry {
                id: "u_legacy".into(),
                agent_id: "ag_stats".into(),
                workspace_cwd: "/repo/a".into(),
                provider: "claude_code".into(),
                account_slot_id: None,
                model: "claude-opus-4-6".into(),
                input_tokens: 2_000,
                output_tokens: 500,
                cache_read_tokens: 8_000,
                cache_write_tokens: 0,
                estimated_cost_usd: 0.0,
                cache_savings_usd: 0.01,
                recorded_at_ms: now_ms - 10_000,
            })
            .expect("record legacy");

        let metrics = TurnTimingMetrics {
            steps: 12,
            model_duration_ms: 14_500,
            tool_duration_ms: 28_000,
            active_generation_ms: 4_000,
            timed_output_tokens: 1_000,
            ttft_sum_ms: 4_800,
            ttft_samples: 8,
            cost_is_official: true,
            entry_kind: UsageEntryKind::Primary,
            turn_id: Some("turn_1".into()),
            ..Default::default()
        };
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_timed".into(),
                    agent_id: "ag_stats".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 4_000,
                    output_tokens: 1_000,
                    cache_read_tokens: 20_000,
                    cache_write_tokens: 500,
                    estimated_cost_usd: 0.125,
                    cache_savings_usd: 0.09,
                    recorded_at_ms: now_ms,
                },
                Some(&metrics),
            )
            .expect("record timed");

        let totals = store.session_telemetry_totals("ag_stats").expect("totals");
        assert_eq!(totals.usage.turns, 2);
        assert_eq!(totals.usage.input_tokens, 6_000);
        assert_eq!(totals.usage.output_tokens, 1_500);
        assert_eq!(totals.timed_output_tokens, 1_000);
        assert_eq!(totals.steps, 12);
        assert_eq!(totals.model_duration_ms, 14_500);
        assert_eq!(totals.tool_duration_ms, 28_000);
        assert_eq!(totals.active_generation_ms, 4_000);
        assert_eq!(totals.ttft_sum_ms, 4_800);
        assert_eq!(totals.ttft_samples, 8);
        assert!(totals.cost_is_official);

        // Adding a non-official paid turn flips `cost_is_official` to false (mixed provenance).
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_est".into(),
                    agent_id: "ag_stats".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 1_000,
                    output_tokens: 200,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.02,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 5_000,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    model_duration_ms: 1_000,
                    tool_duration_ms: 0,
                    active_generation_ms: 800,
                    timed_output_tokens: 200,
                    ttft_sum_ms: 200,
                    ttft_samples: 1,
                    cost_is_official: false,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("turn_2".into()),
                    ..Default::default()
                }),
            )
            .expect("record est");

        let mixed = store
            .session_telemetry_totals("ag_stats")
            .expect("mixed totals");
        assert!(!mixed.cost_is_official);
        assert_eq!(mixed.steps, 13);
        assert_eq!(mixed.timed_output_tokens, 1_200);

        let (latest_entry, latest_metrics) = store
            .latest_usage_entry_with_metrics_for_agent("ag_stats")
            .expect("latest with metrics")
            .expect("present");
        assert_eq!(latest_entry.id, "u_est");
        assert_eq!(latest_metrics.steps, 1);
        assert!(!latest_metrics.cost_is_official);
    }

    #[test]
    fn usage_ledger_entry_kind_turn_id_idempotency_and_rev_monotonicity() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now_ms: i64 = 1_760_000_000_000;
        let (_, rev0) = store
            .session_telemetry_totals_with_rev("ag_idem")
            .expect("rev0");

        // 1. Estimated fallback primary row for turn_1.
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_fb_1".into(),
                    agent_id: "ag_idem".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 1_000,
                    output_tokens: 200,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.01,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    model_duration_ms: 1_000,
                    tool_duration_ms: 0,
                    active_generation_ms: 500,
                    timed_output_tokens: 100,
                    ttft_sum_ms: 200,
                    ttft_samples: 1,
                    cost_is_official: false,
                    is_estimated: true,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("turn_1".into()),
                    ..Default::default()
                }),
            )
            .expect("record fallback");

        // 2. Authoritative TurnUsage arrives for the SAME `(agent_id, turn_1)` -> replaces fallback atomically.
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_auth_1".into(),
                    agent_id: "ag_idem".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 2_000,
                    output_tokens: 500,
                    cache_read_tokens: 10_000,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.05,
                    cache_savings_usd: 0.04,
                    recorded_at_ms: now_ms + 100,
                },
                Some(&TurnTimingMetrics {
                    steps: 3,
                    model_duration_ms: 3_000,
                    tool_duration_ms: 1_500,
                    active_generation_ms: 1_000,
                    timed_output_tokens: 400,
                    ttft_sum_ms: 600,
                    ttft_samples: 2,
                    cost_is_official: true,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("turn_1".into()),
                    ..Default::default()
                }),
            )
            .expect("record auth primary");

        // 3. Subagent & AuxModel rows for the same session: included in tokens/cost, excluded from `turns`!
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_sub_1".into(),
                    agent_id: "ag_idem".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-haiku-4-5".into(),
                    input_tokens: 500,
                    output_tokens: 100,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.002,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 200,
                },
                Some(&TurnTimingMetrics {
                    entry_kind: UsageEntryKind::AuxModel,
                    turn_id: Some("turn_1".into()),
                    cost_is_official: true,
                    ..Default::default()
                }),
            )
            .expect("record aux model");
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_sub_2".into(),
                    agent_id: "ag_idem".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-sonnet-4-6".into(),
                    input_tokens: 300,
                    output_tokens: 50,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.003,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 300,
                },
                Some(&TurnTimingMetrics {
                    entry_kind: UsageEntryKind::Subagent,
                    turn_id: Some("turn_1".into()),
                    cost_is_official: true,
                    ..Default::default()
                }),
            )
            .expect("record subagent");

        // 4. Sub-threshold primary turn (< 250ms active_generation_ms) must not contribute to timed TPS totals.
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_short_2".into(),
                    agent_id: "ag_idem".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-opus-4-6".into(),
                    input_tokens: 200,
                    output_tokens: 80,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.005,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 400,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    model_duration_ms: 200,
                    tool_duration_ms: 0,
                    active_generation_ms: 120,
                    timed_output_tokens: 80,
                    ttft_sum_ms: 80,
                    ttft_samples: 1,
                    cost_is_official: true,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("turn_2".into()),
                    ..Default::default()
                }),
            )
            .expect("record sub-threshold");

        let (totals, rev1) = store
            .session_telemetry_totals_with_rev("ag_idem")
            .expect("totals");
        assert!(rev1 > rev0, "usage_write_rev must monotonically advance");
        assert_eq!(totals.usage.turns, 2, "only primary turns count");
        assert_eq!(
            store.session_usage("ag_idem").expect("session_usage").turns,
            2
        );
        // Tokens = auth_1 (2000/500) + aux (500/100) + sub (300/50) + short_2 (200/80); fallback u_fb_1 was replaced!
        assert_eq!(totals.usage.input_tokens, 3_000);
        assert_eq!(totals.usage.output_tokens, 730);
        assert!((totals.usage.estimated_cost_usd - 0.06).abs() < 1e-9);
        assert_eq!(totals.steps, 4);
        // Timed totals strictly exclude sub-threshold 120ms row!
        assert_eq!(totals.active_generation_ms, 1_000);
        assert_eq!(totals.timed_output_tokens, 400);

        // Latest fallback row prefers `primary` even if a later `subagent` row exists.
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_sub_latest".into(),
                    agent_id: "ag_idem".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "claude_code".into(),
                    account_slot_id: None,
                    model: "claude-haiku-4-5".into(),
                    input_tokens: 10,
                    output_tokens: 5,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.0001,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 900,
                },
                Some(&TurnTimingMetrics {
                    entry_kind: UsageEntryKind::Subagent,
                    ..Default::default()
                }),
            )
            .expect("record later subagent");
        let (latest_entry, latest_metrics) = store
            .latest_usage_entry_with_metrics_for_agent("ag_idem")
            .expect("latest")
            .expect("some");
        assert_eq!(latest_entry.id, "u_short_2");
        assert_eq!(latest_metrics.entry_kind, UsageEntryKind::Primary);
    }

    #[test]
    fn cache_measured_totals_exclude_estimated_and_empty_abort_rows() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now_ms: i64 = 1_760_000_000_000;

        // 1. Authoritative Turn 1 (real cold-start + 7 warm steps)
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_t1".into(),
                    agent_id: "ag_cache".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "antigravity".into(),
                    account_slot_id: None,
                    model: "gemini-4-neon-xhigh".into(),
                    input_tokens: 100_000,
                    output_tokens: 9_000,
                    cache_read_tokens: 450_000,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.40,
                    cache_savings_usd: 0.80,
                    recorded_at_ms: now_ms,
                },
                Some(&TurnTimingMetrics {
                    steps: 8,
                    model_duration_ms: 60_000,
                    tool_duration_ms: 20_000,
                    active_generation_ms: 20_000,
                    timed_output_tokens: 2_300,
                    ttft_sum_ms: 30_000,
                    ttft_samples: 7,
                    cost_is_official: false,
                    is_estimated: false,
                    last_call_cache_hit_pct: Some(97),
                    cache_reset_count: 1,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("t1".into()),
                }),
            )
            .expect("record t1");

        // 2. Authoritative Turn 2 (warm single-step turn)
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_t2".into(),
                    agent_id: "ag_cache".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "antigravity".into(),
                    account_slot_id: None,
                    model: "gemini-4-neon-xhigh".into(),
                    input_tokens: 6_000,
                    output_tokens: 2_600,
                    cache_read_tokens: 100_000,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.06,
                    cache_savings_usd: 0.18,
                    recorded_at_ms: now_ms + 1_000,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    model_duration_ms: 12_000,
                    tool_duration_ms: 0,
                    active_generation_ms: 7_500,
                    timed_output_tokens: 800,
                    ttft_sum_ms: 4_500,
                    ttft_samples: 1,
                    cost_is_official: false,
                    is_estimated: false,
                    last_call_cache_hit_pct: Some(94),
                    cache_reset_count: 0,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("t2".into()),
                }),
            )
            .expect("record t2");

        // 3. Explicit estimated fallback row (`is_estimated = true`, `cache_read_tokens = 0`)
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_est".into(),
                    agent_id: "ag_cache".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "antigravity".into(),
                    account_slot_id: None,
                    model: "gemini-4-neon".into(),
                    input_tokens: 50_000,
                    output_tokens: 1_000,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.10,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 2_000,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    model_duration_ms: 1_000,
                    is_estimated: true,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("t3".into()),
                    ..Default::default()
                }),
            )
            .expect("record est");

        // 4. Legacy pre-migration empty-abort fallback row (`is_estimated = 0`, all output/cache/timing = 0)
        store
            .record_usage_entry_with_metrics(
                &UsageLedgerEntry {
                    id: "u_legacy_abort".into(),
                    agent_id: "ag_cache".into(),
                    workspace_cwd: "/repo/a".into(),
                    provider: "antigravity".into(),
                    account_slot_id: None,
                    model: "gemini-4-neon".into(),
                    input_tokens: 5_793,
                    output_tokens: 0,
                    cache_read_tokens: 0,
                    cache_write_tokens: 0,
                    estimated_cost_usd: 0.011,
                    cache_savings_usd: 0.0,
                    recorded_at_ms: now_ms + 3_000,
                },
                Some(&TurnTimingMetrics {
                    steps: 1,
                    is_estimated: false,
                    entry_kind: UsageEntryKind::Primary,
                    turn_id: Some("t4".into()),
                    ..Default::default()
                }),
            )
            .expect("record legacy abort");

        let totals = store.session_telemetry_totals("ag_cache").expect("totals");
        // Raw usage still sums everything for billing/transparency
        assert_eq!(totals.usage.input_tokens, 161_793);
        assert_eq!(totals.usage.cache_read_tokens, 550_000);
        // Measured cache totals strictly exclude BOTH `u_est` (is_estimated=true) AND `u_legacy_abort`!
        assert_eq!(totals.cache_measured_input_tokens, 106_000);
        assert_eq!(totals.cache_measured_read_tokens, 550_000);
        assert_eq!(totals.cache_measured_write_tokens, 0);
        assert_eq!(totals.cache_reset_count, 1);
        // Latest measured cache hit ignores u_est & u_legacy_abort and resolves Turn 2 (94%)!
        assert_eq!(totals.latest_measured_cache_hit_pct, Some(94));

        // Verify roundtrip of new columns on latest entry
        let (latest_entry, latest_metrics) = store
            .latest_usage_entry_with_metrics_for_agent("ag_cache")
            .expect("latest")
            .expect("present");
        assert_eq!(latest_entry.id, "u_legacy_abort");
        assert!(!latest_metrics.is_estimated);
        assert_eq!(latest_metrics.last_call_cache_hit_pct, None);
    }
}
