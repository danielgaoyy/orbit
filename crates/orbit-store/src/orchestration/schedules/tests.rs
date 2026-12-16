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
