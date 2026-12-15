//! Reservations and replay results scoped to the operation that received the key.

use chrono::Utc;
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError};

/// Result of checking or reserving an idempotency key in `request_receipts`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReceiptOutcome {
    /// Key was absent and has now been atomically reserved as `pending`.
    Reserved,
    /// Identical request already committed; contains serialized result JSON.
    Committed(String),
    /// Identical request is still pending (in flight or interrupted before commit).
    PendingInFlight,
    /// Same key was reused with different request parameters.
    Conflict,
}

impl OrbitStore {
    pub fn check_or_reserve_receipt(
        &self,
        scope: &str,
        key: &str,
        request_hash: &str,
    ) -> Result<ReceiptOutcome, StoreError> {
        let mut conn = self.write_conn()?;
        let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let existing: Option<(String, String, Option<String>)> = tx
            .query_row(
                "SELECT request_hash, status, result_json
                 FROM request_receipts WHERE scope = ?1 AND idempotency_key = ?2",
                params![scope, key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        if let Some((saved_hash, status, result_json)) = existing {
            if saved_hash != request_hash {
                return Ok(ReceiptOutcome::Conflict);
            }
            if status == "committed"
                && let Some(res) = result_json
            {
                return Ok(ReceiptOutcome::Committed(res));
            }
            return Ok(ReceiptOutcome::PendingInFlight);
        }
        tx.execute(
            "INSERT INTO request_receipts (scope, idempotency_key, request_hash, status, result_json, created_at)
             VALUES (?1, ?2, ?3, 'pending', NULL, ?4)",
            params![scope, key, request_hash, Utc::now().to_rfc3339()],
        )?;
        tx.commit()?;
        Ok(ReceiptOutcome::Reserved)
    }

    pub fn commit_receipt(
        &self,
        scope: &str,
        key: &str,
        result_json: &str,
    ) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "UPDATE request_receipts SET status = 'committed', result_json = ?1
             WHERE scope = ?2 AND idempotency_key = ?3",
            params![result_json, scope, key],
        )?;
        Ok(())
    }

    pub fn delete_pending_receipt(&self, scope: &str, key: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "DELETE FROM request_receipts
             WHERE scope = ?1 AND idempotency_key = ?2 AND status = 'pending'",
            params![scope, key],
        )?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn releasing_a_failed_request_only_frees_a_pending_key_in_its_scope() -> Result<(), StoreError>
    {
        let store = OrbitStore::open_in_memory()?;
        let reserve = |scope| store.check_or_reserve_receipt(scope, "k", "request");
        assert_eq!(reserve("agent_create")?, ReceiptOutcome::Reserved);
        assert_eq!(reserve("ws_create")?, ReceiptOutcome::Reserved);
        store.commit_receipt("agent_create", "k", "{}")?;
        store.delete_pending_receipt("agent_create", "k")?;
        assert_eq!(
            reserve("agent_create")?,
            ReceiptOutcome::Committed("{}".into())
        );
        assert_eq!(reserve("ws_create")?, ReceiptOutcome::PendingInFlight);
        store.delete_pending_receipt("ws_create", "k")?;
        assert_eq!(reserve("ws_create")?, ReceiptOutcome::Reserved);
        Ok(())
    }
}
