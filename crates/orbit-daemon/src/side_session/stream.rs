use orbit_protocol::{
    SideQuestionEventPayload, SideQuestionStepRecord, SideQuestionStepStatus,
    SideQuestionWriteBlockNotice,
};
use orbit_providers::side_session::SideTurnEvent;
use tokio::sync::mpsc;

pub(super) struct SideTurnStream<'a> {
    pub(super) output: mpsc::Sender<(String, String, String, SideQuestionEventPayload)>,
    pub(super) scope: &'a str,
    pub(super) thread_id: &'a str,
    pub(super) entry_id: &'a str,
}

pub(super) struct SideTurnTranscript {
    pub(super) answer: String,
    pub(super) thinking: String,
    pub(super) steps: Vec<SideQuestionStepRecord>,
    pub(super) write_blocks: Vec<SideQuestionWriteBlockNotice>,
}

impl SideTurnStream<'_> {
    pub(super) async fn send(&self, payload: SideQuestionEventPayload) {
        if let Ok(permit) = self.output.reserve().await {
            permit.send((
                self.scope.to_owned(),
                self.thread_id.to_owned(),
                self.entry_id.to_owned(),
                payload,
            ));
        }
    }

    pub(super) async fn collect(
        &self,
        mut events: mpsc::UnboundedReceiver<SideTurnEvent>,
    ) -> SideTurnTranscript {
        let mut answer = String::new();
        let mut thinking = String::new();
        let mut steps: Vec<SideQuestionStepRecord> = Vec::new();
        let mut write_blocks: Vec<SideQuestionWriteBlockNotice> = Vec::new();
        while let Some(ev) = events.recv().await {
            let wire_payload = match ev {
                SideTurnEvent::ThinkingDelta(d) => {
                    thinking.push_str(&d);
                    SideQuestionEventPayload::ThinkingDelta { text_delta: d }
                }
                SideTurnEvent::StepStarted(step) => {
                    steps.push(step.clone());
                    SideQuestionEventPayload::StepStarted { step }
                }
                SideTurnEvent::StepUpdated(step) => {
                    if let Some(existing) = steps.iter_mut().find(|s| s.step_id == step.step_id) {
                        *existing = step.clone();
                    } else {
                        steps.push(step.clone());
                    }
                    SideQuestionEventPayload::StepUpdated { step }
                }
                SideTurnEvent::TextDelta(d) => {
                    answer.push_str(&d);
                    SideQuestionEventPayload::TextDelta { text_delta: d }
                }
                SideTurnEvent::WriteBlocked(notice) => {
                    write_blocks.push(notice.clone());
                    SideQuestionEventPayload::WriteBlocked { notice }
                }
            };
            // Keep collecting for persistence when the client disconnects.
            self.send(wire_payload).await;
        }
        SideTurnTranscript {
            answer,
            thinking,
            steps,
            write_blocks,
        }
    }

    pub(super) async fn fail_unfinished_steps(&self, steps: &mut [SideQuestionStepRecord]) {
        for step in settle_unfinished_side_steps(steps, SideQuestionStepStatus::Failed) {
            self.send(SideQuestionEventPayload::StepUpdated { step })
                .await;
        }
    }
}

fn settle_unfinished_side_steps(
    steps: &mut [SideQuestionStepRecord],
    target_status: SideQuestionStepStatus,
) -> Vec<SideQuestionStepRecord> {
    let mut updated = Vec::new();
    for step in steps.iter_mut() {
        if step.status == SideQuestionStepStatus::Running {
            step.status = target_status;
            updated.push(step.clone());
        }
    }
    updated
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_protocol::SideQuestionStepKind;

    #[tokio::test]
    async fn collects_partial_output_after_the_event_receiver_closes() {
        let (output, mut rx) = mpsc::channel(1);
        let stream = SideTurnStream {
            output,
            scope: "scope-a",
            thread_id: "thread-b",
            entry_id: "entry-c",
        };
        let (tx, events) = mpsc::unbounded_channel();
        let forward = async {
            tx.send(SideTurnEvent::TextDelta("one".into()))
                .expect("text");
            let (scope, thread, entry, payload) = rx.recv().await.expect("first event");
            assert_eq!(
                (scope.as_str(), thread.as_str(), entry.as_str()),
                ("scope-a", "thread-b", "entry-c")
            );
            assert_eq!(
                payload,
                SideQuestionEventPayload::TextDelta {
                    text_delta: "one".into()
                }
            );
            drop(rx);
            tx.send(SideTurnEvent::ThinkingDelta("thought".into()))
                .expect("thinking");
            tx.send(SideTurnEvent::TextDelta(" two".into()))
                .expect("more text");
            let mut step = SideQuestionStepRecord {
                step_id: "read".into(),
                kind: SideQuestionStepKind::Read,
                label: "Read".into(),
                path: None,
                command: None,
                detail: None,
                status: SideQuestionStepStatus::Running,
            };
            tx.send(SideTurnEvent::StepStarted(step.clone()))
                .expect("start");
            step.status = SideQuestionStepStatus::Completed;
            tx.send(SideTurnEvent::StepUpdated(step)).expect("update");
            tx.send(SideTurnEvent::WriteBlocked(SideQuestionWriteBlockNotice {
                tool_name: "write".into(),
                reason: "read only".into(),
            }))
            .expect("write blocked");
            drop(tx);
        };
        let (_, transcript) = tokio::join!(forward, stream.collect(events));
        assert_eq!(transcript.answer, "one two");
        assert_eq!(transcript.thinking, "thought");
        assert_eq!(transcript.steps.len(), 1);
        assert_eq!(
            transcript.steps[0].status,
            SideQuestionStepStatus::Completed
        );
        assert_eq!(transcript.write_blocks.len(), 1);
        assert_eq!(transcript.write_blocks[0].tool_name, "write");
    }

    #[test]
    fn settle_unfinished_side_steps_marks_only_running_steps_failed() {
        let make_step = |id: &str, status: SideQuestionStepStatus| SideQuestionStepRecord {
            step_id: id.into(),
            kind: SideQuestionStepKind::Read,
            label: format!("Read {id}"),
            path: None,
            command: None,
            detail: None,
            status,
        };
        let mut steps = vec![
            make_step("s1", SideQuestionStepStatus::Completed),
            make_step("s2", SideQuestionStepStatus::Blocked),
            make_step("s3", SideQuestionStepStatus::Running),
        ];

        let updated = settle_unfinished_side_steps(&mut steps, SideQuestionStepStatus::Failed);
        assert_eq!(updated.len(), 1);
        assert_eq!(updated[0].step_id, "s3");
        assert_eq!(updated[0].status, SideQuestionStepStatus::Failed);
        assert_eq!(steps[0].status, SideQuestionStepStatus::Completed);
        assert_eq!(steps[1].status, SideQuestionStepStatus::Blocked);
        assert_eq!(steps[2].status, SideQuestionStepStatus::Failed);
    }
}
