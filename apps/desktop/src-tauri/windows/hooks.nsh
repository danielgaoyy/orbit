; Orbit Desktop NSIS installer hooks (W-P0-01 / W-P1-05 / R3-B).
; Preserves running orbit.exe shims/daemon across upgrades by retiring any mapped
; $INSTDIR\orbit.exe aside instead of failing with "Error opening file for writing"
; or killing active agent sessions. Never touches protected updater txbackup files.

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

!macro NSIS_HOOK_PREINSTALL
  ; Never sweep retired sidecars or protected updater backups before installation succeeds.
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preinstall_done
    Push $0
    Push $1
    System::Call 'kernel32::GetTickCount() i .r0'
    System::Call 'kernel32::GetCurrentProcessId() i .r1'
    ClearErrors
    Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.nsisbackup.$1.$0"
    IfErrors 0 _orbit_preinstall_renamed
      ; Fallback unique name if a prior tick collided.
      ClearErrors
      Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.nsisbackup.$1.$0.bak"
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
  ; Only sweep stale NSIS backups AFTER verifying the new $INSTDIR\orbit.exe exists.
  ; Migrate any Orbit-Daemon-{sid}-{home_hash} scheduled task or orbit-daemon SCM service
  ; pointing into $INSTDIR\orbit.exe via the native CLI without interrupting running shims.
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_postinstall_done
    !insertmacro _ORBIT_SWEEP_OLD_SIDECARS postinstall_${__LINE__}
    Push $R9
    nsExec::ExecToLog '"$INSTDIR\orbit.exe" daemon windows-lifecycle migrate --install-dir "$INSTDIR"'
    Pop $R9
    StrCmp $R9 "0" _orbit_postinstall_migrate_done
    StrCmp $R9 "5" _orbit_postinstall_migrate_elev _orbit_postinstall_migrate_other
    _orbit_postinstall_migrate_elev:
      DetailPrint "Orbit: Administrator elevation is required to migrate the Orbit Windows service (orbit-daemon). Run 'orbit daemon up --service' from an elevated terminal."
      IfSilent _orbit_postinstall_migrate_done 0
      MessageBox MB_OK|MB_ICONEXCLAMATION "Orbit upgraded successfully, but Administrator privileges are required to migrate the registered Orbit Windows service (orbit-daemon).$\r$\n$\r$\nPlease run 'orbit daemon up --service' from an elevated terminal."
      Goto _orbit_postinstall_migrate_done
    _orbit_postinstall_migrate_other:
      DetailPrint "Orbit: windows-lifecycle migrate returned $R9 (non-fatal)"
    _orbit_postinstall_migrate_done:
    Pop $R9
  _orbit_postinstall_done:
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  ; Distinguish upgrade (/UPDATE -> $UpdateMode == 1, set by Tauri's un.onInit) from full uninstall.
  ${If} $UpdateMode <> 1
    ; Full uninstall: clean up or migrate only supervisors pointing specifically into
    ; $INSTDIR\orbit.exe via the native CLI. Abort if a matching SCM service requires
    ; Administrator elevation so orbit.exe is never deleted out from under a live service.
    IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preuninstall_cli_done
      Push $R9
      nsExec::ExecToLog '"$INSTDIR\orbit.exe" daemon windows-lifecycle uninstall-cleanup --install-dir "$INSTDIR"'
      Pop $R9
      StrCmp $R9 "0" _orbit_preuninstall_cleanup_done
      StrCmp $R9 "5" _orbit_preuninstall_cleanup_elev _orbit_preuninstall_cleanup_other
      _orbit_preuninstall_cleanup_elev:
        DetailPrint "Orbit: Uninstall aborted because Administrator elevation is required to unregister the Orbit Windows service (orbit-daemon) referencing $INSTDIR\orbit.exe."
        Pop $R9
        IfSilent _orbit_preuninstall_abort_silent 0
        MessageBox MB_OK|MB_ICONSTOP "Cannot uninstall Orbit while the registered Orbit Windows service (orbit-daemon) still references $INSTDIR\orbit.exe.$\r$\n$\r$\nRun 'orbit daemon down' from an elevated (Administrator) terminal, then re-run uninstall."
        _orbit_preuninstall_abort_silent:
        Abort "Orbit Uninstall requires Administrator elevation to unregister the orbit-daemon Windows service referencing $INSTDIR\orbit.exe. Run 'orbit daemon down' from an elevated terminal and retry."
      _orbit_preuninstall_cleanup_other:
        DetailPrint "Orbit: windows-lifecycle uninstall-cleanup returned $R9 (non-fatal)"
      _orbit_preuninstall_cleanup_done:
      Pop $R9
    _orbit_preuninstall_cli_done:
    !insertmacro _ORBIT_SWEEP_OLD_SIDECARS preuninstall_${__LINE__}
  ${EndIf}
!macroend
