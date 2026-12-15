; Orbit Desktop NSIS installer hooks (W-P0-01 / W-P1-05 / R3-B / R4-B).
; Preserves running orbit.exe shims/daemon across upgrades by retiring any mapped
; $INSTDIR\orbit.exe aside instead of failing with "Error opening file for writing"
; or killing active agent sessions. Never touches protected updater txbackup files.

!ifndef UnStrStr_INCLUDED
  ${UnStrStr}
!endif

Var OrbitStandaloneBackup

!macro _ORBIT_SWEEP_OLD_SIDECARS SUFFIX
  Push $R0
  Push $R1
  FindFirst $R0 $R1 "$INSTDIR\orbit.exe.old.*"
  _orbit_sweep_old_loop_${SUFFIX}:
    StrCmp $R1 "" _orbit_sweep_old_done_${SUFFIX}
    Delete "$INSTDIR\$R1"
    FindNext $R0 $R1
    Goto _orbit_sweep_old_loop_${SUFFIX}
  _orbit_sweep_old_done_${SUFFIX}:
  FindClose $R0
  FindFirst $R0 $R1 "$INSTDIR\orbit.exe.nsisbackup.*"
  _orbit_sweep_nsis_loop_${SUFFIX}:
    StrCmp $R1 "" _orbit_sweep_nsis_done_${SUFFIX}
    Delete "$INSTDIR\$R1"
    FindNext $R0 $R1
    Goto _orbit_sweep_nsis_loop_${SUFFIX}
  _orbit_sweep_nsis_done_${SUFFIX}:
  FindClose $R0
  Pop $R1
  Pop $R0
!macroend

!macro _ORBIT_RESTORE_STANDALONE_BACKUP SUFFIX
  StrCmp $OrbitStandaloneBackup "" _orbit_restore_done_${SUFFIX}
  IfFileExists "$OrbitStandaloneBackup" 0 _orbit_restore_clear_${SUFFIX}
    ; Remove any partial/corrupt replacement before restoring the original sidecar.
    IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_restore_rename_${SUFFIX}
      ClearErrors
      Delete "$INSTDIR\orbit.exe"
      IfErrors 0 _orbit_restore_rename_${SUFFIX}
        ClearErrors
        Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.partial.${SUFFIX}"
    _orbit_restore_rename_${SUFFIX}:
    ClearErrors
    Rename "$OrbitStandaloneBackup" "$INSTDIR\orbit.exe"
    IfErrors _orbit_restore_failed_${SUFFIX} 0
      DetailPrint "Orbit: Restored original $INSTDIR\orbit.exe from $OrbitStandaloneBackup"
      Goto _orbit_restore_clear_${SUFFIX}
    _orbit_restore_failed_${SUFFIX}:
      DetailPrint "Orbit: WARNING - Failed to restore $OrbitStandaloneBackup back to $INSTDIR\orbit.exe"
      Goto _orbit_restore_done_${SUFFIX}
  _orbit_restore_clear_${SUFFIX}:
  StrCpy $OrbitStandaloneBackup ""
  _orbit_restore_done_${SUFFIX}:
!macroend

; Restore the retired standalone sidecar backup if extraction fails or the user cancels.
; MUI2 generates `.onUserAbort` via `MUI_CUSTOMFUNCTION_ABORT`, while Tauri's template
; does not define `.onInstFailed` or `MUI_CUSTOMFUNCTION_ABORT`.
Function .onInstFailed
  !insertmacro _ORBIT_RESTORE_STANDALONE_BACKUP instfailed_${__LINE__}
FunctionEnd

!define MUI_CUSTOMFUNCTION_ABORT OrbitOnUserAbort
Function OrbitOnUserAbort
  !insertmacro _ORBIT_RESTORE_STANDALONE_BACKUP userabort_${__LINE__}
FunctionEnd

!macro NSIS_HOOK_PREINSTALL
  ; Initialize standalone transaction backup path. Never sweep retired sidecars or
  ; protected updater backups before the replacement sidecar is verified in POSTINSTALL.
  StrCpy $OrbitStandaloneBackup ""
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preinstall_done
    Push $0
    Push $1
    System::Call 'kernel32::GetTickCount() i .r0'
    System::Call 'kernel32::GetCurrentProcessId() i .r1'
    ClearErrors
    Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.nsisbackup.$1.$0"
    IfErrors 0 _orbit_preinstall_primary_ok
      ; Fallback unique name if a prior tick collided.
      ClearErrors
      Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.nsisbackup.$1.$0.bak"
      IfErrors 0 _orbit_preinstall_fallback_ok
        Pop $1
        Pop $0
        Abort "Orbit Setup could not safely retire $INSTDIR\orbit.exe while upgrading. Close any conflicting tool locking orbit.exe and retry."
    _orbit_preinstall_primary_ok:
      StrCpy $OrbitStandaloneBackup "$INSTDIR\orbit.exe.nsisbackup.$1.$0"
      Goto _orbit_preinstall_renamed
    _orbit_preinstall_fallback_ok:
      StrCpy $OrbitStandaloneBackup "$INSTDIR\orbit.exe.nsisbackup.$1.$0.bak"
    _orbit_preinstall_renamed:
    Pop $1
    Pop $0
  _orbit_preinstall_done:
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; Verify the newly installed $INSTDIR\orbit.exe exists, executes cleanly, and reports
  ; the expected ${VERSION} BEFORE deleting $OrbitStandaloneBackup or sweeping stale backups.
  Push $R9
  Push $R8
  Push $R7
  StrCpy $R9 "missing"
  StrCpy $R8 "file not found"
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_postinstall_verify_failed
  nsExec::ExecToStack '"$INSTDIR\orbit.exe" --version'
  Pop $R9
  Pop $R8
  StrCmp $R9 "0" 0 _orbit_postinstall_verify_failed
  _orbit_postinstall_trim_left:
  StrCpy $R7 $R8 1 0
  StrCmp $R7 " " _orbit_postinstall_strip_left
  StrCmp $R7 "$\t" _orbit_postinstall_strip_left
  StrCmp $R7 "$\r" _orbit_postinstall_strip_left
  StrCmp $R7 "$\n" _orbit_postinstall_strip_left
  Goto _orbit_postinstall_trim_right
  _orbit_postinstall_strip_left:
  StrCpy $R8 $R8 "" 1
  Goto _orbit_postinstall_trim_left
  _orbit_postinstall_trim_right:
  StrCpy $R7 $R8 1 -1
  StrCmp $R7 " " _orbit_postinstall_strip_right
  StrCmp $R7 "$\t" _orbit_postinstall_strip_right
  StrCmp $R7 "$\r" _orbit_postinstall_strip_right
  StrCmp $R7 "$\n" _orbit_postinstall_strip_right
  Goto _orbit_postinstall_compare
  _orbit_postinstall_strip_right:
  StrCpy $R8 $R8 -1
  Goto _orbit_postinstall_trim_right
  _orbit_postinstall_compare:
  StrCmp $R8 "orbit ${VERSION}" _orbit_postinstall_verify_ok _orbit_postinstall_verify_failed

  _orbit_postinstall_verify_failed:
    DetailPrint "Orbit: Post-install verification of $INSTDIR\orbit.exe failed (expected version ${VERSION}, exit=$R9, output=$R8). Restoring previous sidecar."
    !insertmacro _ORBIT_RESTORE_STANDALONE_BACKUP postinstall_verify_${__LINE__}
    Pop $R7
    Pop $R8
    Pop $R9
    Abort "Orbit Setup failed to verify $INSTDIR\orbit.exe (expected version ${VERSION}). Any previous orbit.exe has been restored."

  _orbit_postinstall_verify_ok:
  ; Replacement sidecar is verified: remove the transaction backup and sweep stale NSIS backups.
  StrCmp $OrbitStandaloneBackup "" _orbit_postinstall_clear_backup
    Delete "$OrbitStandaloneBackup"
  _orbit_postinstall_clear_backup:
  StrCpy $OrbitStandaloneBackup ""
  !insertmacro _ORBIT_SWEEP_OLD_SIDECARS postinstall_${__LINE__}

  ; Migrate any Orbit-Daemon-{sid}-{home_hash} scheduled task or orbit-daemon SCM service
  ; pointing into $INSTDIR\orbit.exe via the native CLI without interrupting running shims.
  nsExec::ExecToLog '"$INSTDIR\orbit.exe" daemon windows-lifecycle migrate --install-dir "$INSTDIR"'
  Pop $R9
  StrCmp $R9 "0" _orbit_postinstall_migrate_done
  StrCmp $R9 "5" _orbit_postinstall_migrate_elev _orbit_postinstall_migrate_other
  _orbit_postinstall_migrate_elev:
    DetailPrint 'Orbit: Administrator elevation is required to migrate the Orbit Windows service (orbit-daemon). Run "$INSTDIR\orbit.exe" daemon windows-lifecycle migrate --install-dir "$INSTDIR" from an elevated Administrator terminal.'
    IfSilent _orbit_postinstall_migrate_done 0
    MessageBox MB_OK|MB_ICONEXCLAMATION 'Orbit upgraded successfully, but Administrator privileges are required to migrate the registered Orbit Windows service (orbit-daemon).$\r$\n$\r$\nPlease run this command from an elevated (Administrator) terminal:$\r$\n"$INSTDIR\orbit.exe" daemon windows-lifecycle migrate --install-dir "$INSTDIR"'
    Goto _orbit_postinstall_migrate_done
  _orbit_postinstall_migrate_other:
    DetailPrint "Orbit: windows-lifecycle migrate returned $R9 (non-fatal)"
  _orbit_postinstall_migrate_done:
  Pop $R7
  Pop $R8
  Pop $R9
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  ; Distinguish upgrade (/UPDATE -> $UpdateMode == 1, set by Tauri's un.onInit) from full uninstall.
  ${If} $UpdateMode <> 1
    ; Full uninstall: clean up only supervisors pointing specifically into $INSTDIR\orbit.exe
    ; via a verified lifecycle-capable CLI. Never skip verification when $INSTDIR\orbit.exe is
    ; missing — try verified independent runtime CLIs, and abort BEFORE sweeping backups if zero
    ; remaining registrations cannot be established.
    Push $R9
    Push $R8
    Push $R7
    Push $R6
    Push $R5
    Push $R4
    Push $R3

    StrCpy $R4 ""
    IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preuninstall_try_user_cli
      StrCpy $R4 "$INSTDIR\orbit.exe"
      Goto _orbit_preuninstall_run_cli

    _orbit_preuninstall_try_user_cli:
      IfFileExists "$PROFILE\.local\bin\orbit.exe" 0 _orbit_preuninstall_try_user_rt
      nsExec::ExecToStack '"$PROFILE\.local\bin\orbit.exe" daemon windows-lifecycle status --install-dir "$INSTDIR"'
      Pop $R7
      Pop $R6
      StrCmp $R7 "0" 0 _orbit_preuninstall_try_user_rt
      ${UnStrStr} $R5 $R6 '"install_dir_refs_remaining":'
      StrCmp $R5 "" _orbit_preuninstall_try_user_rt
      StrCpy $R4 "$PROFILE\.local\bin\orbit.exe"
      Goto _orbit_preuninstall_run_cli

    _orbit_preuninstall_try_user_rt:
      IfFileExists "$LOCALAPPDATA\OrbitRuntime\current\orbit.exe" 0 _orbit_preuninstall_try_machine_rt
      nsExec::ExecToStack '"$LOCALAPPDATA\OrbitRuntime\current\orbit.exe" daemon windows-lifecycle status --install-dir "$INSTDIR"'
      Pop $R7
      Pop $R6
      StrCmp $R7 "0" 0 _orbit_preuninstall_try_machine_rt
      ${UnStrStr} $R5 $R6 '"install_dir_refs_remaining":'
      StrCmp $R5 "" _orbit_preuninstall_try_machine_rt
      StrCpy $R4 "$LOCALAPPDATA\OrbitRuntime\current\orbit.exe"
      Goto _orbit_preuninstall_run_cli

    _orbit_preuninstall_try_machine_rt:
      ClearErrors
      ReadEnvStr $R3 "ProgramData"
      IfErrors _orbit_preuninstall_missing_cli
      StrCmp $R3 "" _orbit_preuninstall_missing_cli
      IfFileExists "$R3\Orbit\bin\orbit.exe" 0 _orbit_preuninstall_missing_cli
      nsExec::ExecToStack '"$R3\Orbit\bin\orbit.exe" daemon windows-lifecycle status --install-dir "$INSTDIR"'
      Pop $R7
      Pop $R6
      StrCmp $R7 "0" 0 _orbit_preuninstall_missing_cli
      ${UnStrStr} $R5 $R6 '"install_dir_refs_remaining":'
      StrCmp $R5 "" _orbit_preuninstall_missing_cli
      StrCpy $R4 "$R3\Orbit\bin\orbit.exe"
      Goto _orbit_preuninstall_run_cli

    _orbit_preuninstall_missing_cli:
      DetailPrint 'Orbit: Uninstall aborted because $INSTDIR\orbit.exe is missing and no verified independent Orbit runtime CLI could confirm zero remaining service/task registrations for $INSTDIR.'
      Pop $R3
      Pop $R4
      Pop $R5
      Pop $R6
      Pop $R7
      Pop $R8
      Pop $R9
      IfSilent _orbit_preuninstall_missing_silent 0
      MessageBox MB_OK|MB_ICONSTOP 'Cannot safely uninstall Orbit because $INSTDIR\orbit.exe is missing and no verified Orbit runtime CLI could confirm whether background services or scheduled tasks still reference $INSTDIR.$\r$\n$\r$\nReinstall Orbit to repair the installation, or remove any Orbit-Daemon-* scheduled tasks and orbit-daemon Windows service referencing $INSTDIR, then retry uninstall.'
      _orbit_preuninstall_missing_silent:
      Abort 'Orbit Uninstall aborted: $INSTDIR\orbit.exe is missing and zero remaining registrations for $INSTDIR could not be verified. Reinstall Orbit to repair before uninstalling.'

    _orbit_preuninstall_run_cli:
      nsExec::ExecToStack '"$R4" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR"'
      Pop $R9
      Pop $R8
      StrCmp $R9 "0" _orbit_preuninstall_verify_post_cleanup
      StrCmp $R9 "5" _orbit_preuninstall_cleanup_elev _orbit_preuninstall_cleanup_other

      _orbit_preuninstall_verify_post_cleanup:
        ; When using an independent fallback CLI (bundled $INSTDIR\orbit.exe was absent),
        ; double-check read-only status confirms zero remaining references before sweeping backups.
        StrCmp $R4 "$INSTDIR\orbit.exe" _orbit_preuninstall_cleanup_done
        nsExec::ExecToStack '"$R4" daemon windows-lifecycle status --install-dir "$INSTDIR"'
        Pop $R7
        Pop $R6
        StrCmp $R7 "0" 0 _orbit_preuninstall_verify_abort
        ${UnStrStr} $R5 $R6 '"install_dir_refs_remaining":false'
        StrCmp $R5 "" _orbit_preuninstall_verify_abort
        ${UnStrStr} $R5 $R6 '"scm_matches_install_dir":false'
        StrCmp $R5 "" _orbit_preuninstall_verify_abort
        Goto _orbit_preuninstall_cleanup_done

      _orbit_preuninstall_verify_abort:
        StrCpy $R9 "status-check"
        StrCpy $R8 "Post-cleanup status check did not confirm zero remaining references ($R6)"
        Goto _orbit_preuninstall_cleanup_abort

      _orbit_preuninstall_cleanup_elev:
        DetailPrint 'Orbit: Uninstall aborted because Administrator elevation is required to unregister the Orbit Windows service (orbit-daemon) referencing $INSTDIR\orbit.exe.'
        IfSilent _orbit_preuninstall_elev_silent 0
        MessageBox MB_OK|MB_ICONSTOP 'Cannot uninstall Orbit while the registered Orbit Windows service (orbit-daemon) still references $INSTDIR\orbit.exe.$\r$\n$\r$\nRun this command from an elevated (Administrator) terminal, then re-run uninstall:$\r$\n"$R4" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR"'
        _orbit_preuninstall_elev_silent:
        Abort 'Orbit Uninstall requires Administrator elevation to unregister the orbit-daemon Windows service referencing $INSTDIR\orbit.exe. Run "$R4" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR" from an elevated Administrator terminal and retry.'

      _orbit_preuninstall_cleanup_other:
        DetailPrint "Orbit: windows-lifecycle uninstall-cleanup failed (exit=$R9): $R8"
        nsExec::ExecToStack '"$R4" daemon windows-lifecycle status --install-dir "$INSTDIR"'
        Pop $R7
        Pop $R6
        StrCmp $R7 "0" 0 _orbit_preuninstall_cleanup_abort
        ${UnStrStr} $R5 $R6 '"install_dir_refs_remaining":false'
        StrCmp $R5 "" _orbit_preuninstall_cleanup_abort
        ${UnStrStr} $R5 $R6 '"scm_matches_install_dir":false'
        StrCmp $R5 "" _orbit_preuninstall_cleanup_abort
        ${UnStrStr} $R5 $R6 '"task_names":[]'
        StrCmp $R5 "" _orbit_preuninstall_cleanup_abort
        DetailPrint "Orbit: Verified zero remaining registrations for $INSTDIR after uninstall-cleanup exit $R9; continuing uninstall."
        Goto _orbit_preuninstall_cleanup_done

      _orbit_preuninstall_cleanup_abort:
        DetailPrint "Orbit: Uninstall aborted because windows-lifecycle uninstall-cleanup failed (exit=$R9) and status verification did not confirm zero remaining registrations (status_exit=$R7)."
        IfSilent _orbit_preuninstall_other_silent 0
        MessageBox MB_OK|MB_ICONSTOP 'Cannot safely uninstall Orbit because service/task cleanup failed (exit code $R9).$\r$\n$\r$\nDetails: $R8$\r$\n$\r$\nRun this command from an elevated (Administrator) terminal, resolve the error, then retry uninstall:$\r$\n"$R4" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR"'
        _orbit_preuninstall_other_silent:
        Abort 'Orbit Uninstall aborted: windows-lifecycle uninstall-cleanup failed (exit=$R9, status=$R7). Output: $R8'

      _orbit_preuninstall_cleanup_done:
      Pop $R3
      Pop $R4
      Pop $R5
      Pop $R6
      Pop $R7
      Pop $R8
      Pop $R9
    !insertmacro _ORBIT_SWEEP_OLD_SIDECARS preuninstall_${__LINE__}
  ${EndIf}
!macroend
