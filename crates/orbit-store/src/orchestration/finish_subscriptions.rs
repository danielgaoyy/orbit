//! Durable per-host completion and permission watches for orchestrating agents.

use chrono::{DateTime, Utc};
use orbit_protocol::TimelinePayload;
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::{OrbitStore, StoreError, parse_ts};

/// Persisted finish/permission observation intent for an orchestrating caller.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredFinishSubscription {
    pub id: String,
    pub caller_agent_id: String,
    pub child_agent_id: String,
    pub target_host_id: Option<String>,
    pub require_parent_owner: bool,
    pub delivered_perm_ids: Vec<String>,
    pub created_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub min_settled_seq: Option<u64>,
}

fn finish_target_host(host: Option<&str>) -> Option<&str> {
    host.map(str::trim).filter(|h| !h.is_empty())
}

const HAS_CALLER_WATCH: &str =
    "SELECT 1 FROM finish_subscriptions WHERE caller_agent_id = ?1 LIMIT 1";

const SELECT_FINISH_SUBSCRIPTION: &str =
    "SELECT id, caller_agent_id, child_agent_id, target_host_id,
            require_parent_owner, delivered_perm_ids_json, created_at, min_settled_seq
     FROM finish_subscriptions";

fn map_finish_subscription_row(
    row: &rusqlite::Row<'_>,
) -> rusqlite::Result<StoredFinishSubscription> {
    let perms_str: String = row.get(5)?;
    let ts: String = row.get(6)?;
    let min_settled_seq = row
        .get::<_, Option<i64>>(7)?
        .and_then(|n| u64::try_from(n).ok());
    Ok(StoredFinishSubscription {
        id: row.get(0)?,
        caller_agent_id: row.get(1)?,
        child_agent_id: row.get(2)?,
        target_host_id: row.get(3)?,
        require_parent_owner: row.get::<_, i32>(4)? != 0,
        delivered_perm_ids: serde_json::from_str(&perms_str).unwrap_or_default(),
        created_at: parse_ts(&ts),
        min_settled_seq,
    })
}

impl OrbitStore {
    /// Return the most recent assistant message text for finish-notification summaries without loading a provider.
    pub fn last_assistant_message_text(
        &self,
        agent_id: &str,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(
            "SELECT payload_json FROM timeline_events
             WHERE agent_id = ?1 AND event_type = 'assistant_message'
             ORDER BY seq DESC LIMIT 1",
        )?;
        let raw: Option<String> = stmt.query_row(params![agent_id], |r| r.get(0)).optional()?;
        if let Some(json) = raw
            && let Ok(TimelinePayload::AssistantMessage { text, .. }) =
                serde_json::from_str::<TimelinePayload>(&json)
        {
            return Ok(Some(text));
        }
        Ok(None)
    }

    pub fn upsert_finish_subscription(
        &self,
        sub: &StoredFinishSubscription,
    ) -> Result<(), StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let normalized_host = finish_target_host(sub.target_host_id.as_deref());
        // Atomically replace any existing subscription(s) for the same
        // `(caller_agent_id, child_agent_id, target_host_id)` so repeated `register()` calls
        // (which mint a fresh `id`) can never orphan stale rows in SQLite.
        match normalized_host {
            Some(host_id) => {
                tx.execute(
                    "DELETE FROM finish_subscriptions
                     WHERE caller_agent_id = ?1 AND child_agent_id = ?2 AND target_host_id = ?3
                       AND id <> ?4",
                    params![sub.caller_agent_id, sub.child_agent_id, host_id, sub.id],
                )?;
            }
            None => {
                tx.execute(
                    "DELETE FROM finish_subscriptions
                     WHERE caller_agent_id = ?1 AND child_agent_id = ?2
                       AND (target_host_id IS NULL OR TRIM(target_host_id) = '')
                       AND id <> ?3",
                    params![sub.caller_agent_id, sub.child_agent_id, sub.id],
                )?;
            }
        }
        let perms_json = serde_json::to_string(&sub.delivered_perm_ids)?;
        let min_settled_seq_i64 = sub.min_settled_seq.and_then(|s| i64::try_from(s).ok());
        tx.execute(
            "INSERT INTO finish_subscriptions (
                id, caller_agent_id, child_agent_id, target_host_id,
                require_parent_owner, delivered_perm_ids_json, created_at, min_settled_seq
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(id) DO UPDATE SET
                caller_agent_id = excluded.caller_agent_id,
                child_agent_id = excluded.child_agent_id,
                target_host_id = excluded.target_host_id,
                require_parent_owner = excluded.require_parent_owner,
                delivered_perm_ids_json = excluded.delivered_perm_ids_json,
                created_at = excluded.created_at,
                min_settled_seq = excluded.min_settled_seq",
            params![
                sub.id,
                sub.caller_agent_id,
                sub.child_agent_id,
                normalized_host,
                i32::from(sub.require_parent_owner),
                perms_json,
                sub.created_at.to_rfc3339(),
                min_settled_seq_i64,
            ],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_finish_subscriptions(&self) -> Result<Vec<StoredFinishSubscription>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!(
            "{SELECT_FINISH_SUBSCRIPTION} ORDER BY created_at ASC"
        ))?;
        let rows = stmt.query_map([], map_finish_subscription_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn list_finish_subscriptions_for_caller(
        &self,
        caller_agent_id: &str,
    ) -> Result<Vec<StoredFinishSubscription>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!(
            "{SELECT_FINISH_SUBSCRIPTION}
             WHERE caller_agent_id = ?1
             ORDER BY created_at ASC"
        ))?;
        let rows = stmt.query_map(params![caller_agent_id], map_finish_subscription_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn mark_finish_subscription_perm_delivered(
        &self,
        sub_id: &str,
        perm_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        let raw: Option<String> = conn
            .query_row(
                "SELECT delivered_perm_ids_json FROM finish_subscriptions WHERE id = ?1",
                params![sub_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(s) = raw {
            let mut ids: Vec<String> = serde_json::from_str(&s).unwrap_or_default();
            if !ids.iter().any(|x| x == perm_id) {
                ids.push(perm_id.to_string());
                let json = serde_json::to_string(&ids)?;
                conn.execute(
                    "UPDATE finish_subscriptions SET delivered_perm_ids_json = ?1 WHERE id = ?2",
                    params![json, sub_id],
                )?;
            }
        }
        Ok(())
    }

    pub fn delete_finish_subscription(&self, id: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "DELETE FROM finish_subscriptions WHERE id = ?1",
            params![id],
        )?;
        Ok(())
    }

    pub fn delete_finish_subscriptions_for_caller(
        &self,
        caller_agent_id: &str,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "DELETE FROM finish_subscriptions WHERE caller_agent_id = ?1",
            params![caller_agent_id],
        )?;
        Ok(())
    }

    pub fn delete_finish_subscription_for_pair(
        &self,
        caller_agent_id: &str,
        child_agent_id: &str,
        target_host_id: Option<&str>,
    ) -> Result<usize, StoreError> {
        let conn = self.write_conn()?;
        let removed = match finish_target_host(target_host_id) {
            Some(host_id) => conn.execute(
                "DELETE FROM finish_subscriptions
                 WHERE caller_agent_id = ?1 AND child_agent_id = ?2 AND target_host_id = ?3",
                params![caller_agent_id, child_agent_id, host_id],
            )?,
            None => conn.execute(
                "DELETE FROM finish_subscriptions
                 WHERE caller_agent_id = ?1 AND child_agent_id = ?2
                   AND (target_host_id IS NULL OR TRIM(target_host_id) = '')",
                params![caller_agent_id, child_agent_id],
            )?,
        };
        Ok(removed)
    }

    pub fn has_finish_subscriptions_for_caller(
        &self,
        caller_agent_id: &str,
    ) -> Result<bool, StoreError> {
        let conn = self.read_conn()?;
        Ok(conn.prepare(HAS_CALLER_WATCH)?.exists([caller_agent_id])?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caller_watch_exists_stops_at_the_first_child() -> rusqlite::Result<()> {
        let store = OrbitStore::open_in_memory().expect("store");
        let conn = store.write_conn().expect("seed subscriptions");
        let mut insert = conn.prepare(
            "INSERT INTO finish_subscriptions (id, caller_agent_id, child_agent_id, created_at)
             VALUES (?1, ?2, ?1, '2026-01-01T00:00:00Z')",
        )?;
        insert.execute(("unrelated", "other"))?;
        let measure = |sql| -> rusqlite::Result<_> {
            let mut stmt = conn.prepare(sql)?;
            let found = stmt
                .query_row(["parent"], |row| row.get::<_, bool>(0))
                .optional()?
                .unwrap_or(false);
            Ok((found, stmt.get_status(rusqlite::StatementStatus::VmStep)))
        };
        let mut children = 0;
        for n in [0, 1, 16, 128, 1024, 4096] {
            while children < n {
                insert.execute((children, "parent"))?;
                children += 1;
            }
            let (found, steps) = measure(HAS_CALLER_WATCH)?;
            let (counted, count_steps) =
                measure("SELECT COUNT(*) FROM finish_subscriptions WHERE caller_agent_id = ?1")?;
            assert_eq!(found, n > 0);
            assert_eq!(found, counted);
            eprintln!("{n} watches, COUNT {count_steps} steps, LIMIT 1 {steps} steps");
            if n >= 128 {
                assert!(steps < count_steps);
            }
        }
        Ok(())
    }

    #[test]
    fn cancel_finish_subscription_matches_the_registered_host_only() {
        let store = OrbitStore::open_in_memory().expect("store");
        for (id, host) in [
            ("local", None),
            ("remote", Some(" peer ")),
            ("other", Some("other")),
        ] {
            store
                .upsert_finish_subscription(&StoredFinishSubscription {
                    id: id.into(),
                    caller_agent_id: "caller".into(),
                    child_agent_id: "child".into(),
                    target_host_id: host.map(str::to_owned),
                    require_parent_owner: true,
                    delivered_perm_ids: Vec::new(),
                    created_at: Utc::now(),
                    min_settled_seq: None,
                })
                .expect("register");
        }
        let cancel = |host| {
            store
                .delete_finish_subscription_for_pair("caller", "child", host)
                .expect("cancel")
        };
        assert_eq!(cancel(Some(" peer ")), 1);
        assert_eq!(cancel(Some("peer")), 0);
        store
            .execute_raw_sql_batch(
                "UPDATE finish_subscriptions SET target_host_id = '  ' WHERE id = 'local'",
            )
            .expect("legacy local row");
        assert_eq!(cancel(None), 1);
        let rows = store.list_finish_subscriptions().expect("remaining");
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].id, "other");
    }

    #[test]
    fn upsert_finish_subscription_replaces_existing_pair_atomically_without_orphans() {
        let store = OrbitStore::open_in_memory().expect("open store");
        let now = Utc::now();

        // Repeated local registrations for the same `(caller, child, None)` with fresh UUIDs
        // (matching `FinishSubscriptionManager::register`) must atomically replace older rows.
        for idx in 1..=4u32 {
            store
                .upsert_finish_subscription(&StoredFinishSubscription {
                    id: format!("fs_local_{idx}"),
                    caller_agent_id: "ag_caller".into(),
                    child_agent_id: "ag_peer".into(),
                    target_host_id: if idx == 3 { Some("   ".into()) } else { None },
                    require_parent_owner: false,
                    delivered_perm_ids: Vec::new(),
                    created_at: now + chrono::Duration::seconds(idx as i64),
                    min_settled_seq: Some(idx as u64 * 10),
                })
                .expect("upsert local sub");
        }

        // Distinct pair on same caller (different child) and remote host must coexist cleanly.
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_other_child".into(),
                caller_agent_id: "ag_caller".into(),
                child_agent_id: "ag_other".into(),
                target_host_id: None,
                require_parent_owner: true,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(10),
                min_settled_seq: None,
            })
            .expect("upsert other child");
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_remote_1".into(),
                caller_agent_id: "ag_caller".into(),
                child_agent_id: "ag_peer".into(),
                target_host_id: Some("host_remote".into()),
                require_parent_owner: true,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(11),
                min_settled_seq: Some(11),
            })
            .expect("upsert remote 1");
        store
            .upsert_finish_subscription(&StoredFinishSubscription {
                id: "fs_remote_2".into(),
                caller_agent_id: "ag_caller".into(),
                child_agent_id: "ag_peer".into(),
                target_host_id: Some("host_remote".into()),
                require_parent_owner: true,
                delivered_perm_ids: Vec::new(),
                created_at: now + chrono::Duration::seconds(12),
                min_settled_seq: Some(12),
            })
            .expect("upsert remote 2");

        let caller_subs = store
            .list_finish_subscriptions_for_caller("ag_caller")
            .expect("list caller subs");
        let ids: Vec<&str> = caller_subs.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(
            ids,
            vec!["fs_local_4", "fs_other_child", "fs_remote_2"],
            "upsert_finish_subscription must leave strictly 1 row per (caller, child, host) pair"
        );
        assert_eq!(caller_subs[0].target_host_id, None);
        assert_eq!(
            store.list_finish_subscriptions().expect("list all").len(),
            3
        );

        // Deleting the latest active IDs must clear `has_finish_subscriptions_for_caller` completely.
        store
            .delete_finish_subscription("fs_local_4")
            .expect("delete local 4");
        store
            .delete_finish_subscription("fs_other_child")
            .expect("delete other");
        store
            .delete_finish_subscription("fs_remote_2")
            .expect("delete remote 2");
        assert!(
            !store
                .has_finish_subscriptions_for_caller("ag_caller")
                .expect("has subs"),
            "deleting active subscriptions must leave zero orphaned rows"
        );
    }
}
