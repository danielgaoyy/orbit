//! Host-scoped agent profiles and their legacy field defaults.

use orbit_protocol::{AgentProfile, McpToolPolicy, SessionMode};
use rusqlite::{OptionalExtension, params};

use crate::{OrbitStore, StoreError, parse_ts};

const SELECT_PROFILE: &str =
    "SELECT profile_id, name, provider_json, model, effort_json, mode_json,
            when_to_use, system_prompt_append, mcp_policy_json, created_at, updated_at,
            fast_mode, acp_agent_id
     FROM agent_profiles";

fn map_profile_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<AgentProfile> {
    let provider_s: String = row.get(2)?;
    let effort_opt: Option<String> = row.get(4)?;
    let mode_s: String = row.get(5)?;
    let mcp_s: String = row.get(8)?;
    let created_s: String = row.get(9)?;
    let updated_s: String = row.get(10)?;
    let fast_mode: bool = row.get::<_, i32>(11).unwrap_or(0) != 0;
    let acp_agent_id: Option<String> = row.get(12).unwrap_or(None);
    Ok(AgentProfile {
        profile_id: row.get(0)?,
        name: row.get(1)?,
        provider: serde_json::from_str(&provider_s)
            .unwrap_or(orbit_protocol::ProviderKind::Antigravity),
        acp_agent_id,
        model: row.get(3)?,
        effort: effort_opt
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok()),
        fast_mode,
        mode: serde_json::from_str(&mode_s).unwrap_or(SessionMode::AcceptEdits),
        when_to_use: row.get(6)?,
        system_prompt_append: row.get(7)?,
        mcp_policy: serde_json::from_str::<McpToolPolicy>(&mcp_s).unwrap_or_default(),
        created_at: parse_ts(&created_s),
        updated_at: parse_ts(&updated_s),
    })
}

impl OrbitStore {
    pub fn upsert_profile(&self, profile: &AgentProfile) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        let provider_json = serde_json::to_string(&profile.provider)?;
        let effort_json = profile
            .effort
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;
        let mode_json = serde_json::to_string(&profile.mode)?;
        let mcp_policy_json = serde_json::to_string(&profile.mcp_policy)?;
        conn.execute(
            "INSERT INTO agent_profiles (
                profile_id, name, provider_json, model, effort_json, mode_json,
                when_to_use, system_prompt_append, mcp_policy_json, created_at, updated_at,
                fast_mode, acp_agent_id
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
             ON CONFLICT(profile_id) DO UPDATE SET
                name = excluded.name,
                provider_json = excluded.provider_json,
                model = excluded.model,
                effort_json = excluded.effort_json,
                mode_json = excluded.mode_json,
                when_to_use = excluded.when_to_use,
                system_prompt_append = excluded.system_prompt_append,
                mcp_policy_json = excluded.mcp_policy_json,
                updated_at = excluded.updated_at,
                fast_mode = excluded.fast_mode,
                acp_agent_id = excluded.acp_agent_id",
            params![
                profile.profile_id,
                profile.name,
                provider_json,
                profile.model,
                effort_json,
                mode_json,
                profile.when_to_use,
                profile.system_prompt_append,
                mcp_policy_json,
                profile.created_at.to_rfc3339(),
                profile.updated_at.to_rfc3339(),
                i32::from(profile.fast_mode),
                profile.acp_agent_id,
            ],
        )?;
        Ok(())
    }

    pub fn list_profiles(&self) -> Result<Vec<AgentProfile>, StoreError> {
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare(&format!(
            "{SELECT_PROFILE} ORDER BY name COLLATE NOCASE ASC"
        ))?;
        let rows = stmt.query_map([], map_profile_row)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(Into::into)
    }

    pub fn get_profile(&self, profile_id: &str) -> Result<Option<AgentProfile>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            &format!("{SELECT_PROFILE} WHERE profile_id = ?1"),
            params![profile_id],
            map_profile_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn get_profile_by_name(&self, name: &str) -> Result<Option<AgentProfile>, StoreError> {
        let conn = self.read_conn()?;
        conn.query_row(
            &format!("{SELECT_PROFILE} WHERE LOWER(name) = LOWER(?1)"),
            params![name],
            map_profile_row,
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn delete_profile(&self, profile_id: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute(
            "DELETE FROM agent_profiles WHERE profile_id = ?1",
            params![profile_id],
        )?;
        Ok(())
    }
}
