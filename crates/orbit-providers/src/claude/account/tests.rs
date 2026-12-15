use super::*;
use std::sync::atomic::Ordering;

#[tokio::test]
async fn claude_credentials_prefers_local_file_and_gates_keychain_with_backoff() {
    use std::sync::atomic::AtomicUsize;

    assert!(claude_keychain_probe_opt_in_from_value(Some("1")));
    assert!(claude_keychain_probe_opt_in_from_value(Some("true")));
    assert!(claude_keychain_probe_opt_in_from_value(Some(" YES ")));
    assert!(claude_keychain_probe_opt_in_from_value(Some("On")));
    assert!(!claude_keychain_probe_opt_in_from_value(Some("0")));
    assert!(!claude_keychain_probe_opt_in_from_value(Some("false")));
    assert!(!claude_keychain_probe_opt_in_from_value(Some("")));
    assert!(!claude_keychain_probe_opt_in_from_value(None));

    let tmp = std::env::temp_dir().join(format!(
        "orbit_claude_creds_test_{}",
        uuid::Uuid::new_v4().simple()
    ));
    std::fs::create_dir_all(&tmp).expect("mkdir tmp");

    let neg_cache = std::sync::Mutex::new(None);
    let probe_calls = std::sync::Arc::new(AtomicUsize::new(0));
    let t0 = std::time::Instant::now();

    // 1. Default (opt-in disabled): missing local file must NOT invoke Keychain probe.
    let calls = probe_calls.clone();
    let got = load_claude_credentials_json_with(&tmp, false, &neg_cache, t0, move || async move {
        calls.fetch_add(1, Ordering::SeqCst);
        Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#.to_string())
    })
    .await;
    assert_eq!(got, None);
    assert_eq!(probe_calls.load(Ordering::SeqCst), 0);

    // 2. Opt-in enabled + failure -> caches negative result and suppresses repeat probe within backoff.
    let calls = probe_calls.clone();
    let got = load_claude_credentials_json_with(&tmp, true, &neg_cache, t0, move || async move {
        calls.fetch_add(1, Ordering::SeqCst);
        None
    })
    .await;
    assert_eq!(got, None);
    assert_eq!(probe_calls.load(Ordering::SeqCst), 1);

    let calls = probe_calls.clone();
    let within_backoff = t0 + Duration::from_secs(30);
    let got = load_claude_credentials_json_with(
        &tmp,
        true,
        &neg_cache,
        within_backoff,
        move || async move {
            calls.fetch_add(1, Ordering::SeqCst);
            Some(r#"{"claudeAiOauth":{"accessToken":"should-not-run"}}"#.to_string())
        },
    )
    .await;
    assert_eq!(got, None);
    assert_eq!(
        probe_calls.load(Ordering::SeqCst),
        1,
        "negative cache must suppress repeated keychain probe during backoff"
    );

    // 3. After backoff expires -> retries and clears negative cache on success.
    let calls = probe_calls.clone();
    let after_backoff = t0 + CLAUDE_KEYCHAIN_FAILURE_BACKOFF + Duration::from_secs(1);
    let got = load_claude_credentials_json_with(
        &tmp,
        true,
        &neg_cache,
        after_backoff,
        move || async move {
            calls.fetch_add(1, Ordering::SeqCst);
            Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#.to_string())
        },
    )
    .await;
    assert_eq!(
        got.as_deref(),
        Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#)
    );
    assert_eq!(probe_calls.load(Ordering::SeqCst), 2);
    assert!(neg_cache.lock().expect("lock").is_none());

    // 4. Local `.credentials.json` takes priority and never calls Keychain even when opted in.
    std::fs::write(
        tmp.join(".credentials.json"),
        r#"{"claudeAiOauth":{"accessToken":"from-file"}}"#,
    )
    .expect("write local creds");
    let calls = probe_calls.clone();
    let got = load_claude_credentials_json_with(
        &tmp,
        true,
        &neg_cache,
        after_backoff,
        move || async move {
            calls.fetch_add(1, Ordering::SeqCst);
            Some(r#"{"claudeAiOauth":{"accessToken":"from-keychain"}}"#.to_string())
        },
    )
    .await;
    assert_eq!(
        got.as_deref(),
        Some(r#"{"claudeAiOauth":{"accessToken":"from-file"}}"#)
    );
    assert_eq!(
        probe_calls.load(Ordering::SeqCst),
        2,
        "local .credentials.json must bypass keychain probe"
    );

    // 5. Explicit invalidation clears negative backoff cache & formats email labels cleanly.
    *neg_cache.lock().expect("lock") = Some(after_backoff);
    {
        let mut global_guard = claude_keychain_negative_cache()
            .lock()
            .expect("global cache");
        *global_guard = Some(after_backoff);
    }
    invalidate_claude_keychain_negative_cache();
    assert!(
        claude_keychain_negative_cache()
            .lock()
            .expect("global cache")
            .is_none()
    );
    assert_eq!(
        format_claude_account_label(
            Some("dev@example.com"),
            Some("max"),
            Some("default_claude_max_5x")
        )
        .as_deref(),
        Some("dev@example.com (Claude MAX 5x)")
    );
    assert_eq!(
        format_claude_account_label(None, Some("pro"), None).as_deref(),
        Some("Claude PRO")
    );
    assert_eq!(
        format_claude_account_label(Some("dev@example.com"), None, None).as_deref(),
        Some("dev@example.com")
    );

    let _ = std::fs::remove_dir_all(&tmp);
}
