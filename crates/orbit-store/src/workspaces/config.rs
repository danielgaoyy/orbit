//! Agent settings and per-field ordering shared by local edits and shim acknowledgements.

use std::collections::HashMap;

use chrono::Utc;
use orbit_protocol::{AgentStatus, ProviderKind, ReasoningEffort, SessionMode};
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError};

impl OrbitStore {
    /// Allocates a strictly globally monotonic cross-instance field write version inside an active
    /// SQLite transaction without changing `PRAGMA user_version` (`R40-04`).
    pub(crate) fn allocate_next_field_version_tx(
        tx: &rusqlite::Transaction<'_>,
    ) -> Result<i64, StoreError> {
        let cur: i64 = tx
            .query_row(
                "SELECT COALESCE(CAST(value_json AS INTEGER), 0)
                 FROM host_kv
                 WHERE key = 'agent_field_version_seq'",
                [],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0);
        let max_ops: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(op_seq), 0) FROM shim_control_operations",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let max_vers: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(version), 0) FROM agent_field_versions",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        let next = cur.max(max_ops).max(max_vers).saturating_add(1);
        let now_ms = Utc::now().timestamp_millis();
        tx.execute(
            "INSERT INTO host_kv (key, value_json, updated_at_ms)
             VALUES ('agent_field_version_seq', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms",
            params![next.to_string(), now_ms],
        )?;
        Ok(next)
    }

    pub(crate) fn rfc3339_exact_eq(candidate: &str, baseline: &str) -> bool {
        let c = candidate.trim();
        let b = baseline.trim();
        if c.is_empty() || b.is_empty() {
            return false;
        }
        if c == b {
            return true;
        }
        match (
            chrono::DateTime::parse_from_rfc3339(c),
            chrono::DateTime::parse_from_rfc3339(b),
        ) {
            (Ok(ct), Ok(bt)) => ct == bt,
            _ => false,
        }
    }

    /// Allocates a strictly monotonic RFC3339 transaction timestamp for `(agent_id, fields)`
    /// (`R44-01`): guarantees every distinct SQLite write transaction touching any field in
    /// `fields` receives a timestamp strictly greater (`>= +1ns`) than any prior
    /// `agent_field_versions.updated_at` or applied `shim_control_operations.updated_at` for those
    /// fields, while a single control settlement transaction writes the exact same timestamp into
    /// both `shim_control_operations.updated_at` and `agent_field_versions.updated_at`.
    pub(crate) fn next_monotonic_field_timestamp_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        fields: &[&str],
    ) -> Result<String, StoreError> {
        let mut candidate = Utc::now();
        for &field in fields {
            if field.is_empty() {
                continue;
            }
            let prev_ver_ts: Option<String> = tx
                .query_row(
                    "SELECT updated_at FROM agent_field_versions
                     WHERE agent_id = ?1 AND field = ?2",
                    params![agent_id, field],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(ref ts) = prev_ver_ts
                && let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(ts.trim())
            {
                let prev_utc = parsed.with_timezone(&Utc);
                if candidate <= prev_utc {
                    candidate = prev_utc + chrono::Duration::nanoseconds(1);
                }
            }
            let mut stmt = tx.prepare(
                "SELECT updated_at FROM shim_control_operations
                 WHERE agent_id = ?1 AND target_field = ?2 AND status = 'applied'",
            )?;
            let mut rows = stmt.query(params![agent_id, field])?;
            while let Some(row) = rows.next()? {
                let ts: String = row.get(0)?;
                if let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(ts.trim()) {
                    let prev_utc = parsed.with_timezone(&Utc);
                    if candidate <= prev_utc {
                        candidate = prev_utc + chrono::Duration::nanoseconds(1);
                    }
                }
            }
        }
        Ok(candidate.to_rfc3339())
    }

    pub(crate) fn agent_current_field_matches_target_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        field: &str,
        target_value: &str,
    ) -> Result<bool, StoreError> {
        let row: Option<(String, Option<String>, Option<String>, i64)> = tx
            .query_row(
                "SELECT mode_json, model, effort_json, fast_mode FROM agents WHERE agent_id = ?1",
                params![agent_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((mode_json, model, effort_json, fast_mode)) = row else {
            return Ok(false);
        };
        let matches = match field {
            "mode" => mode_json == target_value,
            "model" => model.as_deref().unwrap_or("") == target_value,
            "effort" => effort_json.as_deref().unwrap_or("") == target_value,
            "fast_mode" => {
                let expected = target_value == "true" || target_value == "1";
                (fast_mode != 0) == expected
            }
            _ => false,
        };
        Ok(matches)
    }

    /// Monotonically advances the current projected write version for `(agent_id, field)` so an
    /// older physical shim instance's delayed confirmation can NEVER regress a newer instance's
    /// adopted setting (`R40-04` / `R42-02`). Records `source_op_id` (`""` for local writes).
    pub(crate) fn advance_agent_field_version_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        field: &str,
        version: i64,
        now_str: &str,
        source_op_id: &str,
    ) -> Result<(), StoreError> {
        if field.is_empty() || version <= 0 {
            return Ok(());
        }
        tx.execute(
            "INSERT INTO agent_field_versions (agent_id, field, version, updated_at, source_op_id)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(agent_id, field) DO UPDATE SET
                version = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.version
                    ELSE agent_field_versions.version
                END,
                updated_at = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.updated_at
                    ELSE agent_field_versions.updated_at
                END,
                source_op_id = CASE
                    WHEN excluded.version > agent_field_versions.version THEN excluded.source_op_id
                    ELSE agent_field_versions.source_op_id
                END",
            params![agent_id, field, version, now_str, source_op_id],
        )?;
        Ok(())
    }

    pub(crate) fn advance_local_agent_fields_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        fields: &[&str],
        now: &str,
    ) -> Result<(), StoreError> {
        if fields.is_empty() {
            return Ok(());
        }
        let version = Self::allocate_next_field_version_tx(tx)?;
        for &field in fields {
            Self::advance_agent_field_version_tx(tx, agent_id, field, version, now, "")?;
        }
        Ok(())
    }

    pub fn update_agent_mode(&self, agent_id: &str, mode: &SessionMode) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        Self::update_agent_mode_tx(&tx, agent_id, mode)?;
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn update_agent_mode_tx(
        tx: &rusqlite::Transaction<'_>,
        agent_id: &str,
        mode: &SessionMode,
    ) -> Result<(), StoreError> {
        let mode_json = serde_json::to_string(mode)?;
        let fields = &["mode"];
        let now = Self::next_monotonic_field_timestamp_tx(tx, agent_id, fields)?;
        tx.execute(
            "UPDATE agents SET mode_json = ?1, updated_at = ?2 WHERE agent_id = ?3",
            params![mode_json, now, agent_id],
        )?;
        Self::advance_local_agent_fields_tx(tx, agent_id, fields, &now)
    }

    pub fn update_agent_config(
        &self,
        agent_id: &str,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let effort_json = effort.as_ref().map(serde_json::to_string).transpose()?;
        let fields: &[&str] = if fast_mode.is_some() {
            &["model", "effort", "fast_mode"]
        } else {
            &["model", "effort"]
        };
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        if let Some(fm) = fast_mode {
            tx.execute(
                "UPDATE agents SET model = ?1, effort_json = ?2, fast_mode = ?3, updated_at = ?4 WHERE agent_id = ?5",
                params![model, effort_json, i64::from(fm), now, agent_id],
            )?;
        } else {
            tx.execute(
                "UPDATE agents SET model = ?1, effort_json = ?2, updated_at = ?3 WHERE agent_id = ?4",
                params![model, effort_json, now, agent_id],
            )?;
        }
        Self::advance_local_agent_fields_tx(&tx, agent_id, fields, &now)?;
        tx.commit()?;
        Ok(())
    }

    pub fn update_agent_model(
        &self,
        agent_id: &str,
        model: Option<&str>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let fields: &[&str] = if fast_mode.is_some() {
            &["model", "fast_mode"]
        } else {
            &["model"]
        };
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        if let Some(fm) = fast_mode {
            tx.execute(
                "UPDATE agents SET model = ?1, fast_mode = ?2, updated_at = ?3 WHERE agent_id = ?4",
                params![model, i64::from(fm), now, agent_id],
            )?;
        } else {
            tx.execute(
                "UPDATE agents SET model = ?1, updated_at = ?2 WHERE agent_id = ?3",
                params![model, now, agent_id],
            )?;
        }
        Self::advance_local_agent_fields_tx(&tx, agent_id, fields, &now)?;
        tx.commit()?;
        Ok(())
    }

    pub fn switch_agent_provider(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        model: Option<&str>,
        effort: Option<ReasoningEffort>,
        fast_mode: bool,
        acp_agent_id: Option<&str>,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let provider_json = serde_json::to_string(&provider)?;
        let effort_json = effort.as_ref().map(serde_json::to_string).transpose()?;
        let status_json = serde_json::to_string(&AgentStatus::Idle)?;
        let fields = &["model", "effort", "fast_mode"];
        let now = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, fields)?;
        let clean_acp_id = if provider == ProviderKind::Acp {
            acp_agent_id
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
        } else {
            None
        };
        tx.execute(
            "UPDATE agents
             SET provider_json = ?1, model = ?2, effort_json = ?3, fast_mode = ?4,
                 persistence_ref = NULL, status_json = ?5, updated_at = ?6, acp_agent_id = ?7
             WHERE agent_id = ?8",
            params![
                provider_json,
                model,
                effort_json,
                i64::from(fast_mode),
                status_json,
                now,
                clean_acp_id,
                agent_id
            ],
        )?;
        Self::advance_local_agent_fields_tx(&tx, agent_id, fields, &now)?;
        tx.commit()?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent_fields(
        &self,
        agent_id: &str,
        title: Option<&str>,
        model: Option<Option<&str>>,
        effort: Option<Option<ReasoningEffort>>,
        mode: Option<&SessionMode>,
        labels: Option<&HashMap<String, String>>,
        handle: Option<&str>,
        task_summary: Option<&str>,
        fast_mode: Option<bool>,
    ) -> Result<(), StoreError> {
        use rusqlite::types::Value as SqlValue;

        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;

        let mut fields = Vec::new();
        let mut set_clauses: Vec<String> = Vec::new();
        let mut bind_vals: Vec<SqlValue> = Vec::new();
        let mut push_field = |col: &'static str, val: SqlValue| {
            bind_vals.push(val);
            set_clauses.push(format!("{col} = ?{}", bind_vals.len()));
        };

        if let Some(t) = title {
            push_field("title", SqlValue::Text(t.to_string()));
        }
        if let Some(m) = model {
            fields.push("model");
            push_field(
                "model",
                match m {
                    Some(s) => SqlValue::Text(s.to_string()),
                    None => SqlValue::Null,
                },
            );
        }
        if let Some(e) = effort {
            fields.push("effort");
            let eff_val = match e {
                Some(eff) => SqlValue::Text(serde_json::to_string(&eff)?),
                None => SqlValue::Null,
            };
            push_field("effort_json", eff_val);
        }
        if let Some(md) = mode {
            fields.push("mode");
            push_field("mode_json", SqlValue::Text(serde_json::to_string(md)?));
        }
        if labels.is_some() || handle.is_some() {
            let existing_row: Option<(Option<String>, String)> = tx
                .query_row(
                    "SELECT handle, labels_json FROM agents WHERE agent_id = ?1",
                    params![agent_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let Some((existing_handle, raw_json)) = existing_row else {
                tx.commit()?;
                return Ok(());
            };
            let mut merged: HashMap<String, String> =
                serde_json::from_str(&raw_json).unwrap_or_default();
            let mut labels_dirty = false;

            if let Some(lbls) = labels {
                for (k, v) in lbls {
                    if v.is_empty() {
                        merged.remove(k);
                    } else {
                        merged.insert(k.clone(), v.clone());
                    }
                }
                labels_dirty = true;
            }
            if let Some(h) = handle {
                let trimmed = h.trim();
                if !trimmed.is_empty()
                    && let Some(old) = existing_handle.as_deref()
                    && !old.trim().is_empty()
                    && !old.trim().eq_ignore_ascii_case(trimmed)
                {
                    crate::workspace_sync::record_previous_handle_alias(&mut merged, old, trimmed);
                    labels_dirty = true;
                }
                push_field(
                    "handle",
                    if trimmed.is_empty() {
                        SqlValue::Null
                    } else {
                        SqlValue::Text(trimmed.to_string())
                    },
                );
            }
            if labels_dirty {
                push_field(
                    "labels_json",
                    SqlValue::Text(serde_json::to_string(&merged)?),
                );
            }
        }
        if let Some(ts) = task_summary {
            let trimmed = ts.trim();
            push_field(
                "task_summary",
                if trimmed.is_empty() {
                    SqlValue::Null
                } else {
                    SqlValue::Text(trimmed.to_string())
                },
            );
        }
        if let Some(fm) = fast_mode {
            fields.push("fast_mode");
            push_field("fast_mode", SqlValue::Integer(i64::from(fm)));
        }

        if set_clauses.is_empty() {
            tx.commit()?;
            return Ok(());
        }

        let now_str = Self::next_monotonic_field_timestamp_tx(&tx, agent_id, &fields)?;
        bind_vals.push(SqlValue::Text(now_str.clone()));
        set_clauses.push(format!("updated_at = ?{}", bind_vals.len()));
        bind_vals.push(SqlValue::Text(agent_id.to_string()));
        let sql = format!(
            "UPDATE agents SET {} WHERE agent_id = ?{}",
            set_clauses.join(", "),
            bind_vals.len()
        );
        tx.execute(&sql, rusqlite::params_from_iter(bind_vals))?;
        Self::advance_local_agent_fields_tx(&tx, agent_id, &fields, &now_str)?;
        tx.commit()?;
        Ok(())
    }
}
