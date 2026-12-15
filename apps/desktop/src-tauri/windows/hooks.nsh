; Orbit Desktop NSIS installer hooks (W-P0-01 / W-P1-05).
; Preserves running orbit.exe shims/daemon across upgrades by retiring any mapped
; $INSTDIR\orbit.exe aside instead of failing with "Error opening file for writing"
; or killing active agent sessions.

!macro _ORBIT_SWEEP_OLD_SIDECARS
  Push $R0
  Push $R1
  FindFirst $R0 $R1 "$INSTDIR\orbit.exe.old.*"
  _orbit_sweep_loop:
    StrCmp $R1 "" _orbit_sweep_done
    Delete "$INSTDIR\$R1"
    FindNext $R0 $R1
    Goto _orbit_sweep_loop
  _orbit_sweep_done:
  FindClose $R0
  Pop $R1
  Pop $R0
!macroend

!macro NSIS_HOOK_PREINSTALL
  !insertmacro _ORBIT_SWEEP_OLD_SIDECARS

  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_preinstall_done
    Push $0
    Push $1
    System::Call 'kernel32::GetTickCount() i .r0'
    System::Call 'kernel32::GetCurrentProcessId() i .r1'
    ClearErrors
    Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.old.$1.$0"
    IfErrors 0 _orbit_preinstall_renamed
      ; Fallback unique name if a prior tick collided.
      Rename "$INSTDIR\orbit.exe" "$INSTDIR\orbit.exe.old.$1.$0.bak"
    _orbit_preinstall_renamed:
    Pop $1
    Pop $0
  _orbit_preinstall_done:
!macroend

!macro NSIS_HOOK_POSTINSTALL
  !insertmacro _ORBIT_SWEEP_OLD_SIDECARS

  ; Best-effort: if an existing OrbitDaemon scheduled task was registered against
  ; $INSTDIR\orbit.exe, migrate it cleanly to %USERPROFILE%\.local\bin\orbit.exe
  ; without interrupting running shims.
  IfFileExists "$INSTDIR\orbit.exe" 0 _orbit_postinstall_done
    nsExec::Exec 'powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command "try { $$inst = [IO.Path]::GetFullPath(\"$INSTDIR\orbit.exe\"); $$xml = (& schtasks.exe /Query /TN OrbitDaemon /XML 2>$$null) -join \"`n\"; if ($$xml -and $$xml.IndexOf($$inst, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $$dstDir = Join-Path $$env:USERPROFILE \".local\bin\"; New-Item -ItemType Directory -Force -Path $$dstDir | Out-Null; $$dst = Join-Path $$dstDir \"orbit.exe\"; $$tmp = Join-Path $$dstDir (\"orbit.new.\" + $$PID + \".exe\"); Copy-Item -Force $$inst $$tmp; if (Test-Path $$dst) { Rename-Item -Force $$dst (\"orbit.exe.old.\" + $$PID) }; Move-Item -Force $$tmp $$dst; & $$dst daemon up *>$$null } } catch {}"'
  _orbit_postinstall_done:
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  ; Distinguish upgrade (/UPDATE) from full uninstall.
  Push $R0
  Push $R1
  ${GetParameters} $R0
  ClearErrors
  ${GetOptions} $R0 "/UPDATE" $R1
  IfErrors 0 _orbit_preuninstall_upgrade
    ; Full uninstall: only remove/migrate OrbitDaemon task if it points specifically
    ; to $INSTDIR\orbit.exe. Always preserve independent runtimes and %USERPROFILE%\.orbit.
    nsExec::Exec 'powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command "try { $$inst = [IO.Path]::GetFullPath(\"$INSTDIR\orbit.exe\"); $$xml = (& schtasks.exe /Query /TN OrbitDaemon /XML 2>$$null) -join \"`n\"; if ($$xml -and $$xml.IndexOf($$inst, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $$standalone = Join-Path $$env:USERPROFILE \".local\bin\orbit.exe\"; if (Test-Path $$standalone) { & $$standalone daemon up *>$$null } else { & schtasks.exe /Delete /TN OrbitDaemon /F *>$$null } } } catch {}"'
    !insertmacro _ORBIT_SWEEP_OLD_SIDECARS
  _orbit_preuninstall_upgrade:
  Pop $R1
  Pop $R0
!macroend
