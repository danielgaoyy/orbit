//! Compare the auxiliary data published with a Stage view.

use super::*;

pub(super) fn auxiliary_changed(
    cached: &CachedAgentStage,
    permissions: &[TimelineItemView],
    questions: &[TimelineItemView],
    plan_approval: &Option<stage::PendingPlanApprovalView>,
    turn_diffs: &[DiffFileView],
    insights: &stage::SessionInsightsView,
) -> bool {
    !pending_gate_items_equal(&cached.pending_permissions, permissions)
        || !pending_gate_items_equal(&cached.pending_questions, questions)
        || &*cached.pending_plan_approval != plan_approval
        || cached.session_turn_diffs.as_slice() != turn_diffs
        || &*cached.insights != insights
}

fn pending_gate_items_equal(a: &[TimelineItemView], b: &[TimelineItemView]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    if a.is_empty() {
        return true;
    }
    a.iter().zip(b.iter()).all(|(lhs, rhs)| match (lhs, rhs) {
        (
            TimelineItemView::PermissionRequest {
                seq: s1,
                request_id: r1,
                title: t1,
                allowed_decisions: d1,
                resolved_decision: res1,
                guardian_assessment: g1,
                diff_files: df1,
                ..
            },
            TimelineItemView::PermissionRequest {
                seq: s2,
                request_id: r2,
                title: t2,
                allowed_decisions: d2,
                resolved_decision: res2,
                guardian_assessment: g2,
                diff_files: df2,
                ..
            },
        ) => {
            s1 == s2
                && r1 == r2
                && t1 == t2
                && d1 == d2
                && res1 == res2
                && g1.as_ref().map(|g| {
                    (
                        g.risk_level,
                        g.confidence.to_bits(),
                        g.decision,
                        g.reason.as_str(),
                    )
                }) == g2.as_ref().map(|g| {
                    (
                        g.risk_level,
                        g.confidence.to_bits(),
                        g.decision,
                        g.reason.as_str(),
                    )
                })
                && df1 == df2
        }
        (
            TimelineItemView::QuestionRequest {
                seq: s1,
                request_id: r1,
                questions: q1,
                resolved_answers: res1,
                ..
            },
            TimelineItemView::QuestionRequest {
                seq: s2,
                request_id: r2,
                questions: q2,
                resolved_answers: res2,
                ..
            },
        ) => s1 == s2 && r1 == r2 && q1.len() == q2.len() && res1 == res2,
        _ => false,
    })
}
