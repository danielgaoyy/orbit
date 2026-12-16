//! One host's in-memory replica. JS owns the socket and encrypted IndexedDB transactions.
#[cfg(test)]
use std::cell::Cell;
use std::cell::RefCell;
use std::collections::HashMap;

use orbit_client_core::{catalog, contract, personal_agent, stage, subagents, viewmodel::*};
use orbit_crypto::PairingOffer;
use orbit_protocol::{AgentStatus, PROTOCOL_VERSION};
use wasm_bindgen::prelude::*;

use super::{error, from_js, js};

mod inbound;
mod projection;
mod timeline;
use projection::CachedStage;
use timeline::Timeline;

#[wasm_bindgen]
pub struct WasmHost {
    detail: HostDetailView,
    timelines: HashMap<String, Timeline>,
    // Summary revisions can change without changing the epoch of retained events.
    timeline_epochs: HashMap<String, u64>,
    git_statuses: HashMap<String, orbit_protocol::GitStatusSnapshot>,
    git_diffs: HashMap<(String, Option<String>), String>,
    synced_composer_drafts: HashMap<String, orbit_protocol::ComposerDraftState>,
    stage_cache: RefCell<HashMap<String, CachedStage>>,
    #[cfg(test)]
    projection_count: Cell<usize>,
}

#[wasm_bindgen]
impl WasmHost {
    #[wasm_bindgen(constructor)]
    pub fn new(profile: JsValue, cached: JsValue) -> Result<Self, JsError> {
        let offer: PairingOffer = from_js(profile)?;
        let mut detail = if cached.is_null() || cached.is_undefined() {
            HostDetailView::default()
        } else {
            from_js(cached)?
        };
        detail.host = HostCardView {
            host_id: offer.host_id,
            display_name: offer.hostname.clone(),
            hostname: offer.hostname,
            daemon_pubkey_b64: offer.daemon_pubkey_b64,
            direct_endpoints: offer.direct_endpoints,
            relay_url: offer.relay_url,
            client_protocol_version: PROTOCOL_VERSION,
            ..Default::default()
        };
        Ok(Self {
            detail,
            timelines: HashMap::new(),
            timeline_epochs: HashMap::new(),
            git_statuses: HashMap::new(),
            git_diffs: HashMap::new(),
            synced_composer_drafts: HashMap::new(),
            stage_cache: RefCell::new(HashMap::new()),
            #[cfg(test)]
            projection_count: Cell::new(0),
        })
    }

    pub fn synced_composer_draft(&self, scope_key: &str) -> Result<JsValue, JsError> {
        js(&self.synced_composer_drafts.get(scope_key.trim()))
    }

    pub fn list_synced_composer_drafts(&self) -> Result<JsValue, JsError> {
        let mut out: Vec<&orbit_protocol::ComposerDraftState> =
            self.synced_composer_drafts.values().collect();
        out.sort_by_key(|d| d.revision);
        js(&out)
    }

    pub fn git_review(&self, cwd: String, path: Option<String>) -> Result<JsValue, JsError> {
        let raw = self
            .git_diffs
            .get(&(cwd.clone(), path.clone()))
            .map_or("", String::as_str);
        js(&project_git_review(
            self.detail.revision,
            &self.detail.host.host_id,
            &cwd,
            path.as_deref(),
            raw,
            self.git_statuses.get(&cwd).cloned(),
        ))
    }
    pub fn snapshot(&self) -> Result<JsValue, JsError> {
        js(&self.detail)
    }
    pub fn card(&self) -> Result<JsValue, JsError> {
        js(&self.detail.host)
    }
    pub fn connection(&mut self, state: JsValue, message: Option<String>) -> Result<(), JsError> {
        self.detail.host.connection_state = from_js(state)?;
        self.detail.host.last_error = message;
        self.detail.revision += 1;
        Ok(())
    }

    /// Returns the affected conversation, an empty string for host metadata, or null for a pure RPC response.
    pub fn receive(&mut self, json: &str) -> Result<Option<String>, JsError> {
        self.receive_wire(json).map_err(error)
    }

    pub fn cursor(&self, agent: &str) -> f64 {
        self.timelines
            .get(agent)
            .and_then(|t| t.events.last_key_value())
            .map_or(0., |(seq, _)| *seq as f64)
    }
    pub fn events(&self, agent: &str) -> Result<JsValue, JsError> {
        js(&self.event_list(agent))
    }
    pub fn stage(&self, agent_id: &str) -> Result<JsValue, JsError> {
        self.ensure_cached_stage(agent_id);
        let cache = self.stage_cache.borrow();
        if let Some(entry) = cache.get(agent_id) {
            js(&entry.stage)
        } else {
            drop(cache);
            js(&self.project_stage(agent_id))
        }
    }

    pub fn stage_delta(
        &self,
        agent: &str,
        since_revision: f64,
        tail_limit: Option<u32>,
    ) -> Result<JsValue, JsError> {
        js(&self.compute_stage_delta(agent, since_revision, tail_limit))
    }

    pub fn timeline(&self, agent_id: &str) -> Result<JsValue, JsError> {
        let agent = self.detail.agents.iter().find(|a| a.agent_id == agent_id);
        let items = project_timeline_items_for_agent(
            &self.event_list(agent_id),
            agent,
            &self.detail.agents,
        );
        js(
            &serde_json::json!({"host_id":self.detail.host.host_id,"agent":agent,"items":items,"revision":self.detail.revision}),
        )
    }
    pub fn oldest(&self, agent: &str) -> f64 {
        self.timelines
            .get(agent)
            .filter(|t| t.older)
            .and_then(|t| t.events.first_key_value())
            .map_or(0., |(seq, _)| *seq as f64)
    }
}

#[wasm_bindgen]
pub fn resolve_model_selection(req: JsValue, live: JsValue) -> Result<JsValue, JsError> {
    let req: contract::ModelSelectionRequest = from_js(req)?;
    let catalogs = catalog::effective_provider_catalogs(&from_js::<Vec<_>>(live)?);
    js(&catalog::resolve_model_selection(
        &catalogs,
        req.provider,
        req.desired_model.as_deref(),
        req.desired_effort,
    ))
}

#[wasm_bindgen]
pub fn get_personal_agent_briefing(
    hosts: JsValue,
    primary_router_host_id: Option<String>,
    now_ms: Option<f64>,
) -> Result<JsValue, JsError> {
    let details: Vec<HostDetailView> = from_js(hosts)?;
    let empty_read = HashMap::new();
    let empty_previews = HashMap::new();
    let inputs: Vec<personal_agent::BriefingHostInput<'_>> = details
        .iter()
        .map(|d| personal_agent::BriefingHostInput {
            host_id: d.host.host_id.as_str(),
            host_name: d.host.display_name.as_str(),
            online: matches!(
                d.host.connection_state,
                HostConnectionState::OnlineDirect | HostConnectionState::OnlineRelay
            ),
            agents: d.agents.as_slice(),
            pending_permissions: d.pending_permissions.as_slice(),
            conditional_timers: d.conditional_timers.as_slice(),
            goal_runs: d.goal_runs.as_slice(),
            agent_read_at_ms: &empty_read,
            step_previews: &empty_previews,
        })
        .collect();
    let now = now_ms
        .filter(|v| v.is_finite() && *v > 0.0)
        .map(|v| v as i64)
        .unwrap_or(0);
    js(&personal_agent::build_personal_agent_briefing(
        &inputs,
        primary_router_host_id.as_deref(),
        now,
    ))
}

#[cfg(test)]
mod tests;
