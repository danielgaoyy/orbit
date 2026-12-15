; Orbit Desktop NSIS installer hooks (W-P0-01 / W-P1-05).
; Preserves running orbit.exe shims/daemon across upgrades by retiring any mapped
; $INSTDIR\orbit.exe aside instead of failing with "Error opening file for writing"
; or killing active agent sessions.

!macro _ORBIT_SWEEP_OLD_SIDECARS SUFFIX
  Push $R0
  Push $R1
  FindFirst $R0 $R1 "$INSTDIR\orbit.exe.old.*"
  _orbit_sweep_loop_${SUFFIX}:
    StrCmp $R1 "" _orbit_sweep_done_${SUFFIX}
    Delete "$INSTDIR\$R1"
    FindNext $R0 $R1
    Goto _orbit_sweep_loop_${SUFFIX}
  _orbit_sweep_done_${SUFFIX}:
  FindClose $R0
  Pop $R1
  Pop $R0
!macroend

!macro NSIS_HOOK_PREINSTALL
  ; Never sweep orbit.exe.old.* or protected updater backups before installation succeeds.
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preinstall_done
    Push $0
    Push $1
    System::Call 'kernel32::GetTickCount() i .r0'
    System::Call 'kernel32::GetCurrentProcessId() i .r1'
    ClearErrors
    Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.old.$1.$0"
    IfErrors 0 _orbit_preinstall_renamed
      ; Fallback unique name if a prior tick collided.
      ClearErrors
      Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.old.$1.$0.bak"
      IfErrors 0 _orbit_preinstall_renamed
        Pop $1
        Pop $0
        Abort "Orbit Setup could not safely retire $INSTDIR\orbit.exe while upgrading. Close any conflicting tool locking orbit.exe and retry."
    _orbit_preinstall_renamed:
    Pop $1
    Pop $0
  _orbit_preinstall_done:
!macroend

!macro NSIS_HOOK_POSTINSTALL
  !insertmacro _ORBIT_SWEEP_OLD_SIDECARS postinstall_${__LINE__}

  ; Migrate any Orbit-Daemon-{sid}-{home_hash} scheduled task or orbit-daemon SCM service
  ; pointing into $INSTDIR\orbit.exe via the native CLI without interrupting running shims.
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_postinstall_done
    Push $R9
    nsExec::ExecToLog '"$INSTDIR\orbit.exe" daemon windows-lifecycle migrate --install-dir "$INSTDIR"'
    Pop $R9
    StrCmp $R9 "0" _orbit_postinstall_migrate_ok
      DetailPrint "Orbit: windows-lifecycle migrate returned $R9 (non-fatal)"
    _orbit_postinstall_migrate_ok:
    Pop $R9
  _orbit_postinstall_done:
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  ; Distinguish upgrade (/UPDATE -> $UpdateMode == 1, set by Tauri's un.onInit) from full uninstall.
  ${If} $UpdateMode <> 1
    ; Full uninstall: clean up or migrate only supervisors pointing specifically into
    ; $INSTDIR\orbit.exe via the native CLI. Always preserve independent runtimes and ORBIT_HOME.
    IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preuninstall_cli_done
      Push $R9
      nsExec::ExecToLog '"$INSTDIR\orbit.exe" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR"'
      Pop $R9
      StrCmp $R9 "0" _orbit_preuninstall_cleanup_ok
        DetailPrint "Orbit: windows-lifecycle uninstall-cleanup returned $R9 (non-fatal)"
      _orbit_preuninstall_cleanup_ok:
      Pop $R9
    _orbit_preuninstall_cli_done:
    !insertmacro _ORBIT_SWEEP_OLD_SIDECARS preuninstall_${__LINE__}
  ${EndIf}
!macroend
