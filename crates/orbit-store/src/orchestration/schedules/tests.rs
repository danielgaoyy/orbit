use super::*;

fn heartbeat(id: &str, agent_id: &str) -> ScheduleSpec {
    let now = Utc::now();
    ScheduleSpec {
        schedule_id: id.into(),
        kind: ScheduleKind::Heartbeat,
        name: id.into(),
        cron_expr: "0 * * * * *".into(),
        timezone: Some("UTC".into()),
        prompt: "Check progress".into(),
        status: ScheduleStatus::Active,
        target: ScheduleTarget::ExistingAgent {
            agent_id: agent_id.into(),
        },
        max_runs: Some(5),
        run_count: 1,
        expires_at: None,
        last_run_at: Some(now),
        next_run_at: Some(now + chrono::Duration::minutes(1)),
        created_by_agent: Some("caller".into()),
        created_at: now,
        updated_at: now,
        mesh_scope: MeshScope::new("work", ["peer".into()]),
    }
}

#[test]
fn updating_schedule_without_mesh_scope_preserves_previous_scope() -> Result<(), StoreError> {
    let store = OrbitStore::open_in_memory()?;
    let mut schedule = heartbeat("hb", "agent");
    store.upsert_schedule(&schedule)?;
    assert_eq!(
        store.list_schedules(false)?,
        std::slice::from_ref(&schedule)
    );
    let scope = schedule.mesh_scope.take();
    schedule.status = ScheduleStatus::Completed;
    store.upsert_schedule(&schedule)?;
    schedule.mesh_scope = scope;
    assert!(store.list_schedules(false)?.is_empty());
    assert_eq!(store.get_schedule("hb")?.as_ref(), Some(&schedule));
    assert_eq!(store.list_schedules(true)?, [schedule]);
    Ok(())
}

#[test]
fn finishing_a_run_keeps_its_agent_and_workspace_until_schedule_deletion() -> Result<(), StoreError>
{
    let store = OrbitStore::open_in_memory()?;
    store.upsert_schedule(&heartbeat("hb", "agent"))?;
    let mut run = ScheduleRunRecord {
        run_id: "r1".into(),
        schedule_id: "hb".into(),
        agent_id: Some("agent".into()),
        workspace_id: Some("workspace".into()),
        status: ScheduleRunStatus::Running,
        summary: None,
        error: None,
        started_at: Utc::now(),
        finished_at: None,
    };
    store.insert_schedule_run(&run)?;
    run.status = ScheduleRunStatus::Succeeded;
    run.summary = Some("Done".into());
    store.finish_schedule_run("r1", run.status, None, None, run.summary.as_deref(), None)?;
    let rows = store.list_schedule_runs("hb", 1)?;
    assert_eq!(rows.len(), 1);
    assert!(rows[0].finished_at.is_some());
    run.finished_at = rows[0].finished_at;
    assert_eq!(rows, [run]);
    store.delete_schedule("hb")?;
    assert!(store.list_schedule_runs("hb", 1)?.is_empty());
    Ok(())
}

#[test]
fn heartbeat_cleanup_rolls_back_all_deletes_on_error() -> Result<(), StoreError> {
    let store = OrbitStore::open_in_memory()?;
    let mut older = heartbeat("old", "agent");
    older.status = ScheduleStatus::Completed;
    let mut newer = heartbeat("new", "agent");
    newer.created_at = older.created_at + chrono::Duration::minutes(1);
    for schedule in [&older, &newer] {
        store.upsert_schedule(schedule)?;
    }
    store.execute_raw_sql_batch(
        "CREATE TRIGGER reject_old BEFORE DELETE ON schedules WHEN OLD.schedule_id = 'old'
         BEGIN SELECT RAISE(ABORT, 'delete failed'); END",
    )?;
    assert!(store.delete_heartbeats_for_agent("agent").is_err());
    let remaining = store.list_schedules(true)?;
    assert_eq!(remaining.len(), 2);
    store.execute_raw_sql_batch("DROP TRIGGER reject_old")?;
    assert_eq!(store.delete_heartbeats_for_agent("agent")?, ["new", "old"]);
    Ok(())
}

#[test]
fn only_active_heartbeats_for_this_agent_prevent_idle_cleanup() -> Result<(), StoreError> {
    let store = OrbitStore::open_in_memory()?;
    let mut regular = heartbeat("regular", "agent");
    regular.kind = ScheduleKind::Schedule;
    let mut paused = heartbeat("paused", "agent");
    paused.status = ScheduleStatus::Paused;
    let mut done = heartbeat("done", "agent");
    done.status = ScheduleStatus::Completed;
    for schedule in [regular, paused, done, heartbeat("other", "agent-two")] {
        store.upsert_schedule(&schedule)?;
    }
    assert!(!store.has_active_heartbeats_for_agent("agent")?);
    assert!(store.has_active_heartbeats_for_agent("agent-two")?);
    store.upsert_schedule(&heartbeat("legacy", "agent"))?;
    store.execute_raw_sql_batch(
        r#"UPDATE schedules SET status = 'legacy', target_json = '{ "agent_id": "agent", "type": "existing_agent" }'
           WHERE schedule_id = 'legacy'"#,
    )?;
    assert_eq!(
        store.get_schedule("legacy")?.expect("heartbeat").status,
        ScheduleStatus::Active
    );
    assert!(store.has_active_heartbeats_for_agent("agent")?);
    let mut removed = store.delete_heartbeats_for_agent("agent")?;
    removed.sort();
    assert_eq!(removed, ["done", "legacy", "paused"]);
    assert!(!store.has_active_heartbeats_for_agent("agent")?);
    assert!(store.has_active_heartbeats_for_agent("agent-two")?);
    assert!(store.get_schedule("regular")?.is_some());
    Ok(())
}

#[test]
fn list_active_heartbeat_agent_ids_matches_legacy_predicate() -> Result<(), StoreError> {
    let store = OrbitStore::open_in_memory()?;
    let mut regular = heartbeat("regular", "ag_reg");
    regular.kind = ScheduleKind::Schedule;
    let mut paused = heartbeat("paused", "ag_paused");
    paused.status = ScheduleStatus::Paused;
    let mut done = heartbeat("done", "ag_done");
    done.status = ScheduleStatus::Completed;
    for schedule in [
        regular,
        paused,
        done,
        heartbeat("active_a", "ag_a"),
        heartbeat("legacy_b", "ag_b"),
    ] {
        store.upsert_schedule(&schedule)?;
    }
    store.execute_raw_sql_batch(
        r#"UPDATE schedules SET status = 'legacy_unknown' WHERE schedule_id = 'legacy_b'"#,
    )?;

    let active = store.list_active_heartbeat_agent_ids()?;
    assert!(active.contains("ag_a"));
    assert!(active.contains("ag_b"));
    assert!(!active.contains("ag_reg"));
    assert!(!active.contains("ag_paused"));
    assert!(!active.contains("ag_done"));
    Ok(())
}

#[test]
fn insert_schedule_run_prunes_terminal_history_without_touching_running_or_siblings()
-> Result<(), StoreError> {
    use chrono::Duration;
    use orbit_protocol::{ScheduleRunRecord, ScheduleRunStatus};

    let store = OrbitStore::open_in_memory()?;
    store.upsert_schedule(&heartbeat("sched_a", "ag_a"))?;
    store.upsert_schedule(&heartbeat("sched_b", "ag_b"))?;

    let base = Utc::now() - Duration::seconds(1_000);
    // 1. Insert a long-running `Running` record at the oldest timestamp.
    store.insert_schedule_run(&ScheduleRunRecord {
        run_id: "run_active".into(),
        schedule_id: "sched_a".into(),
        agent_id: Some("ag_a".into()),
        workspace_id: None,
        status: ScheduleRunStatus::Running,
        summary: None,
        error: None,
        started_at: base - Duration::seconds(5_000),
        finished_at: None,
    })?;

    // 2. Insert a sibling schedule's run that must remain untouched.
    store.insert_schedule_run(&ScheduleRunRecord {
        run_id: "run_sibling".into(),
        schedule_id: "sched_b".into(),
        agent_id: Some("ag_b".into()),
        workspace_id: None,
        status: ScheduleRunStatus::Succeeded,
        summary: Some("ok".into()),
        error: None,
        started_at: base - Duration::seconds(4_000),
        finished_at: Some(base - Duration::seconds(3_999)),
    })?;

    // 3. Insert MAX + 40 terminal runs (including identical timestamps to verify stable tie-breaking).
    let total_terminal = super::MAX_TERMINAL_RUNS_PER_SCHEDULE + 40;
    for i in 0..total_terminal {
        let ts = base + Duration::seconds((i / 3) as i64);
        store.insert_schedule_run(&ScheduleRunRecord {
            run_id: format!("run_term_{i:04}"),
            schedule_id: "sched_a".into(),
            agent_id: Some("ag_a".into()),
            workspace_id: None,
            status: if i % 2 == 0 {
                ScheduleRunStatus::Skipped
            } else {
                ScheduleRunStatus::Succeeded
            },
            summary: Some("tick".into()),
            error: None,
            started_at: ts,
            finished_at: Some(ts),
        })?;
    }

    let runs_a = store.list_schedule_runs("sched_a", 1_000)?;
    let running_count = runs_a
        .iter()
        .filter(|r| r.status == ScheduleRunStatus::Running)
        .count();
    let terminal_count = runs_a
        .iter()
        .filter(|r| r.status != ScheduleRunStatus::Running)
        .count();
    assert_eq!(
        running_count, 1,
        "in-flight Running record must never be pruned by busy-skip bursts"
    );
    assert_eq!(
        terminal_count,
        super::MAX_TERMINAL_RUNS_PER_SCHEDULE,
        "terminal runs must be bounded to MAX_TERMINAL_RUNS_PER_SCHEDULE"
    );
    assert!(runs_a.iter().any(|r| r.run_id == "run_active"));
    assert!(
        runs_a
            .iter()
            .any(|r| r.run_id == format!("run_term_{:04}", total_terminal - 1))
    );
    assert!(!runs_a.iter().any(|r| r.run_id == "run_term_0000"));

    // Confirm `finish_schedule_run` updates the surviving `run_active` row, keeps it visible
    // (because it is the most recently completed run), AND keeps total terminal rows bounded.
    store.finish_schedule_run(
        "run_active",
        ScheduleRunStatus::Succeeded,
        Some("ag_a"),
        None,
        Some("done"),
        None,
    )?;
    let after_finish = store.list_schedule_runs("sched_a", 1_000)?;
    assert_eq!(
        after_finish.len(),
        super::MAX_TERMINAL_RUNS_PER_SCHEDULE,
        "finishing long-running row must keep terminal history within retention cap"
    );
    assert!(
        after_finish
            .iter()
            .any(|r| { r.run_id == "run_active" && r.status == ScheduleRunStatus::Succeeded })
    );

    // Sibling schedule untouched.
    let runs_b = store.list_schedule_runs("sched_b", 10)?;
    assert_eq!(runs_b.len(), 1);
    assert_eq!(runs_b[0].run_id, "run_sibling");

    // 4. Multiple concurrent Running runs transitioning to terminal via `finish_schedule_run`
    //    WITHOUT any subsequent `insert_schedule_run` must still respect the terminal cap.
    store.upsert_schedule(&heartbeat("sched_c", "ag_c"))?;
    let total_concurrent = super::MAX_TERMINAL_RUNS_PER_SCHEDULE + 5;
    for i in 0..total_concurrent {
        let ts = base + Duration::seconds(i as i64);
        store.insert_schedule_run(&ScheduleRunRecord {
            run_id: format!("run_conc_{i:04}"),
            schedule_id: "sched_c".into(),
            agent_id: Some("ag_c".into()),
            workspace_id: None,
            status: ScheduleRunStatus::Running,
            summary: None,
            error: None,
            started_at: ts,
            finished_at: None,
        })?;
    }
    assert_eq!(
        store.list_schedule_runs("sched_c", 500)?.len(),
        total_concurrent,
        "all concurrent Running rows must be preserved until finished"
    );
    for i in 0..total_concurrent {
        store.finish_schedule_run(
            &format!("run_conc_{i:04}"),
            ScheduleRunStatus::Succeeded,
            Some("ag_c"),
            None,
            Some("finished"),
            None,
        )?;
    }
    let runs_c = store.list_schedule_runs("sched_c", 500)?;
    assert_eq!(
        runs_c.len(),
        super::MAX_TERMINAL_RUNS_PER_SCHEDULE,
        "finish_schedule_run must enforce terminal cap even without a follow-up insert"
    );
    Ok(())
}
