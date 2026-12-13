//! Native Codex threads share the parent's app-server connection. Only explicit
//! lineage or a parent activity item authorizes routing a different thread here.

use super::{
    CodexActorState, CodexCollabSubagentTracker, CodexNotificationOutcome, DriverEvent,
    ProviderKind, ProviderSubagentDescriptor, ProviderSubagentStatus, TimelinePayload,
    ToolCallDetail, ToolCallStatus, build_codex_file_change_detail, codex_shell_detail,
    map_codex_item_status, truncate_str,
};
use chrono::Utc;
use serde_json::{Value, json};
use tokio::sync::mpsc;

fn nonempty(value: &Value) -> Option<&str> {
    value.as_str().map(str::trim).filter(|s| !s.is_empty())
}

impl CodexActorState {
    /// Some app-servers send only activity markers on the parent connection.
    /// Read a bounded tail without resuming the child or blocking on its reply.
    pub(super) async fn read_subagent_items(&mut self, child: &str) {
        let mut next = self.next_id as i64;
        let Ok(id) = self.core.rpc_registry.reserve_rpc_id(&mut next).await else {
            return;
        };
        self.next_id = next as u64;
        let request = json!({
            "id": id, "method": "thread/turns/list",
            "params": {"threadId": child, "limit": 1, "sortDirection": "desc", "itemsView": "full"}
        });
        if self
            .shim
            .write_stdin_line(request.to_string())
            .await
            .is_ok()
        {
            self.collab_subagents
                .pending_reads
                .insert(id.to_string(), child.into());
        }
    }
}

impl CodexCollabSubagentTracker {
    fn known(&self, child: &str) -> Option<&ProviderSubagentDescriptor> {
        self.running_subagents
            .get(child)
            .or_else(|| self.settled.get(child))
    }

    pub(super) fn descriptor(&self, parent: &str, child: &str) -> ProviderSubagentDescriptor {
        let now = Utc::now();
        self.known(child)
            .cloned()
            .unwrap_or_else(|| ProviderSubagentDescriptor {
                subagent_id: child.into(),
                parent_agent_id: parent.into(),
                parent_subagent_id: None,
                title: "Codex Subagent".into(),
                subtitle: Some("Codex".into()),
                model: None,
                status: ProviderSubagentStatus::Running,
                created_at: now,
                updated_at: now,
            })
    }

    pub(super) async fn publish(
        &mut self,
        mut desc: ProviderSubagentDescriptor,
        tx: &mpsc::Sender<DriverEvent>,
    ) {
        if self.known(&desc.subagent_id).is_some_and(|prev| {
            prev.status == desc.status
                && prev.title == desc.title
                && prev.subtitle == desc.subtitle
                && prev.model == desc.model
                && prev.parent_subagent_id == desc.parent_subagent_id
        }) {
            return;
        }
        desc.updated_at = Utc::now();
        self.track(&desc);
        let _ = tx.send(DriverEvent::ProviderSubagentUpsert(desc)).await;
    }

    pub(super) async fn thread_started(
        &mut self,
        parent: &str,
        root: &str,
        thread: &Value,
        tx: &mpsc::Sender<DriverEvent>,
    ) {
        // app-server v2 uses subAgent, older session records use subagent.
        let source = &thread["source"];
        let spawn = &source.get("subAgent").unwrap_or(&source["subagent"])["thread_spawn"];
        let Some(owner) =
            nonempty(&thread["parentThreadId"]).or_else(|| nonempty(&spawn["parent_thread_id"]))
        else {
            return;
        };
        let Some(child) = nonempty(&thread["id"]) else {
            return;
        };
        if root.is_empty()
            || root == "unknown"
            || child == root
            || child == owner
            || (owner != root && self.known(owner).is_none())
        {
            return;
        }
        let mut desc = self.descriptor(parent, child);
        desc.parent_subagent_id = (owner != root).then(|| owner.to_owned());
        if let Some(name) = nonempty(&spawn["agent_path"])
            .or_else(|| nonempty(&thread["agentNickname"]))
            .or_else(|| nonempty(&thread["agentRole"]))
        {
            desc.title = truncate_str(name, 72);
        }
        if let Some(model) = nonempty(&thread["model"]) {
            desc.model = Some(model.to_owned());
        }
        if let Some(preview) = nonempty(&thread["preview"]) {
            desc.subtitle = Some(truncate_str(preview, 240));
        }
        self.publish(desc, tx).await;
    }

    pub(super) async fn activity(
        &mut self,
        parent: &str,
        root: &str,
        item: &Value,
        is_done: bool,
        tx: &mpsc::Sender<DriverEvent>,
    ) -> CodexNotificationOutcome {
        let Some(child) = nonempty(&item["agentThreadId"]).filter(|id| *id != root) else {
            return CodexNotificationOutcome::Continue;
        };
        let mut desc = self.descriptor(parent, child);
        let kind = item["kind"].as_str();
        // The *item* can be completed while the child has only just started.
        match kind {
            Some("started") => {
                self.live_replies.remove(child);
                desc.status = ProviderSubagentStatus::Running;
            }
            Some("interacted") => {}
            Some("interrupted") => desc.status = ProviderSubagentStatus::Canceled,
            Some("completed") if desc.status == ProviderSubagentStatus::Running => {
                desc.status = ProviderSubagentStatus::Completed;
            }
            Some("completed") => {}
            _ => return CodexNotificationOutcome::Continue,
        }
        if let Some(path) = nonempty(&item["agentPath"]) {
            desc.title = truncate_str(path, 72);
        }
        if let Some(model) = nonempty(&item["model"]) {
            desc.model = Some(model.to_owned());
        }
        self.publish(desc.clone(), tx).await;
        if kind == Some("started")
            && is_done
            && let Some(id) = nonempty(&item["id"])
        {
            let _ = tx
                .send(DriverEvent::ToolCall {
                    call_id: id.into(),
                    status: ToolCallStatus::Completed,
                    detail: ToolCallDetail::Subagent {
                        child_agent_id: Some(child.into()),
                        role: desc.title,
                        prompt_preview: desc.subtitle.filter(|s| s != "Codex").unwrap_or_default(),
                        provider: Some(ProviderKind::Codex),
                        model: desc.model,
                        error_preview: None,
                    },
                    background_task: None,
                })
                .await;
        }
        if is_done
            && matches!(kind, Some("completed" | "interrupted"))
            && !self.live_replies.contains(child)
            && !root.is_empty()
            && root != "unknown"
        {
            return CodexNotificationOutcome::ReadSubagent(child.into());
        }
        CodexNotificationOutcome::Continue
    }

    pub(super) async fn child_notification(
        &mut self,
        child: &str,
        method: &str,
        params: &Value,
        tx: &mpsc::Sender<DriverEvent>,
    ) {
        let Some(mut desc) = self.known(child).cloned() else {
            return;
        };
        match method {
            "item/started" | "item/completed" => {
                self.forward_item(child, &params["item"], method == "item/completed", tx)
                    .await;
                return;
            }
            "item/agentMessage/delta" => {
                if let Some(id) = nonempty(&params["itemId"])
                    && let Some(delta) = params["delta"].as_str().filter(|s| !s.is_empty())
                {
                    let key = format!("{child}:{id}");
                    let mut text = self.messages.remove(&key).unwrap_or_default();
                    text.push_str(delta);
                    self.messages.insert(key, text.clone());
                    forward(
                        child,
                        TimelinePayload::AssistantMessage {
                            item_id: id.into(),
                            text,
                            streaming: true,
                        },
                        tx,
                    )
                    .await;
                }
                return;
            }
            "turn/started" => {
                self.live_replies.remove(child);
                desc.status = ProviderSubagentStatus::Running;
            }
            "turn/completed" => {
                desc.status = match params["turn"]["status"].as_str() {
                    Some("failed") => ProviderSubagentStatus::Failed,
                    Some("interrupted") => ProviderSubagentStatus::Canceled,
                    _ => ProviderSubagentStatus::Completed,
                };
            }
            "thread/closed" if desc.status == ProviderSubagentStatus::Running => {
                desc.status = ProviderSubagentStatus::Canceled;
            }
            _ => return,
        }
        self.publish(desc, tx).await;
    }

    pub(super) async fn receive_items(
        &mut self,
        child: &str,
        response: &Value,
        tx: &mpsc::Sender<DriverEvent>,
    ) {
        // A new turn or a live final message can race the history response.
        if self.running_subagents.contains_key(child) || self.live_replies.contains(child) {
            return;
        }
        let Some(turn) = response.pointer("/result/data/0") else {
            return;
        };
        let Some(items) = turn["items"].as_array() else {
            return;
        };
        for item in items {
            self.forward_item(child, item, true, tx).await;
        }
        if let Some(mut desc) = self.settled.get(child).cloned()
            && desc.status == ProviderSubagentStatus::Completed
            && let Some(status @ ("failed" | "interrupted")) = turn["status"].as_str()
        {
            desc.status = super::map_codex_collab_agent_status(status);
            self.publish(desc, tx).await;
        }
    }

    async fn forward_item(
        &mut self,
        child: &str,
        item: &Value,
        done: bool,
        tx: &mpsc::Sender<DriverEvent>,
    ) {
        let Some(id) = nonempty(&item["id"]) else {
            return;
        };
        let payload = match item["type"].as_str() {
            Some("agentMessage") if done => {
                let buffered = self.messages.complete(&format!("{child}:{id}"));
                let Some(text) = item["text"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .or(buffered.as_deref())
                else {
                    return;
                };
                self.live_replies.insert(child.to_owned());
                TimelinePayload::AssistantMessage {
                    item_id: id.into(),
                    text: text.into(),
                    streaming: false,
                }
            }
            Some("userMessage") if done => {
                let Some(content) = item["content"].as_array() else {
                    return;
                };
                let text = content
                    .iter()
                    .filter(|part| part["type"] == "text")
                    .filter_map(|part| part["text"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n");
                if text.trim().is_empty() {
                    return;
                }
                TimelinePayload::UserPrompt {
                    message_id: id.into(),
                    text,
                    badges: Vec::new(),
                }
            }
            kind => {
                let detail = match kind {
                    Some("commandExecution") => codex_shell_detail(item),
                    Some("fileChange") => {
                        let Some(changes) = item["changes"].as_array() else {
                            return;
                        };
                        build_codex_file_change_detail(changes)
                    }
                    Some("webSearch") => ToolCallDetail::Search {
                        query: item["query"].as_str().unwrap_or_default().into(),
                        scope: None,
                    },
                    _ => return,
                };
                TimelinePayload::ToolCall {
                    call_id: id.into(),
                    status: map_codex_item_status(item["status"].as_str(), done),
                    detail,
                    background_task: None,
                }
            }
        };
        forward(child, payload, tx).await;
    }
}

async fn forward(child: &str, payload: TimelinePayload, tx: &mpsc::Sender<DriverEvent>) {
    let _ = tx
        .send(DriverEvent::ProviderSubagentTimeline {
            subagent_id: child.into(),
            payload,
            dedupe_key: None,
        })
        .await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn only_owned_threads_stream_and_sibling_message_ids_are_isolated() {
        let (tx, mut rx) = mpsc::channel(32);
        let mut tracker = CodexCollabSubagentTracker::default();
        for thread in [
            json!({"id":"unrelated","parentThreadId":"elsewhere"}),
            json!({"id":"fork","forkedFromId":"root"}),
            json!({"id":"root","parentThreadId":"root"}),
        ] {
            tracker.thread_started("parent", "root", &thread, &tx).await;
        }
        tracker
            .child_notification(
                "unrelated",
                "item/completed",
                &json!({
                    "item":{"type":"agentMessage","id":"a","text":"unrelated"}
                }),
                &tx,
            )
            .await;
        assert!(rx.try_recv().is_err());

        for thread in [
            json!({"id":"one","parentThreadId":"root","agentNickname":"Reviewer"}),
            json!({"id":"two","parentThreadId":null,"source":{"subAgent":{"thread_spawn":{"parent_thread_id":"root","agent_path":"/root/two"}}}}),
            json!({"id":"nested","source":{"subagent":{"thread_spawn":{"parent_thread_id":"two"}}}}),
        ] {
            tracker.thread_started("parent", "root", &thread, &tx).await;
            assert!(
                matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentUpsert(desc))
                if desc.parent_agent_id == "parent" && desc.status == ProviderSubagentStatus::Running)
            );
        }
        assert_eq!(
            tracker
                .known("nested")
                .and_then(|d| d.parent_subagent_id.as_deref()),
            Some("two")
        );

        for (child, delta, expected) in [("one", "A", "A"), ("two", "B", "B"), ("one", "C", "AC")] {
            tracker
                .child_notification(
                    child,
                    "item/agentMessage/delta",
                    &json!({
                        "itemId":"same","delta":delta
                    }),
                    &tx,
                )
                .await;
            assert!(
                matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentTimeline {
                subagent_id, payload: TimelinePayload::AssistantMessage {text, streaming:true, ..}, ..
            }) if subagent_id == child && text == expected)
            );
        }
        tracker
            .child_notification(
                "one",
                "item/completed",
                &json!({
                    "item":{"id":"same","type":"agentMessage","text":"Final A"}
                }),
                &tx,
            )
            .await;
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentTimeline {
            subagent_id, payload: TimelinePayload::AssistantMessage {text, streaming:false, ..}, ..
        }) if subagent_id == "one" && text == "Final A")
        );
        tracker
            .child_notification(
                "two",
                "item/completed",
                &json!({
                    "item":{"id":"cmd","type":"commandExecution","command":"pwd","exitCode":0}
                }),
                &tx,
            )
            .await;
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentTimeline {
            subagent_id, payload: TimelinePayload::ToolCall {status:ToolCallStatus::Completed, detail:ToolCallDetail::Shell{command,..}, ..}, ..
        }) if subagent_id == "two" && command == "pwd")
        );
    }

    #[tokio::test]
    async fn activity_preserves_metadata_and_terminal_states_until_followup() {
        let (tx, mut rx) = mpsc::channel(32);
        let mut tracker = CodexCollabSubagentTracker::default();
        for item in [
            json!({"kind":"started","agentThreadId":"root"}),
            json!({"kind":"started","agentThreadId":" "}),
            json!({"kind":"unknown","agentThreadId":"child"}),
        ] {
            tracker.activity("parent", "root", &item, true, &tx).await;
        }
        assert!(rx.try_recv().is_err());
        let start = json!({"kind":"started","agentThreadId":"child","agentPath":"/root/qa","model":"model","id":"spawn"});
        tracker.activity("parent", "root", &start, true, &tx).await;
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentUpsert(desc))
            if desc.status == ProviderSubagentStatus::Running && desc.title == "/root/qa")
        );
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ToolCall { detail: ToolCallDetail::Subagent {child_agent_id:Some(id),..},..}) if id=="child")
        );
        tracker
            .child_notification(
                "child",
                "turn/completed",
                &json!({"turn":{"status":"failed"}}),
                &tx,
            )
            .await;
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentUpsert(desc))
            if desc.status == ProviderSubagentStatus::Failed)
        );
        for kind in ["completed", "interacted"] {
            tracker
                .activity(
                    "parent",
                    "root",
                    &json!({"kind":kind,"agentThreadId":"child","model":null}),
                    true,
                    &tx,
                )
                .await;
        }
        assert!(
            rx.try_recv().is_err(),
            "a generic completion must not overwrite the failure"
        );
        tracker
            .child_notification("child", "turn/started", &json!({}), &tx)
            .await;
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentUpsert(desc))
            if desc.status == ProviderSubagentStatus::Running && desc.model.as_deref()==Some("model"))
        );
        tracker
            .activity(
                "parent",
                "root",
                &json!({"kind":"interrupted","agentThreadId":"child"}),
                true,
                &tx,
            )
            .await;
        assert!(
            matches!(rx.try_recv(), Ok(DriverEvent::ProviderSubagentUpsert(desc))
            if desc.status == ProviderSubagentStatus::Canceled)
        );
        tracker
            .settle_all_running(ProviderSubagentStatus::Completed, &tx)
            .await;
        assert!(rx.try_recv().is_err());
    }
}
