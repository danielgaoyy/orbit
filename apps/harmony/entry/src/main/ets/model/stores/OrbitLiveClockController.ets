/**
 * Centralized 1Hz / 1-minute UI clock controller for HarmonyOS.
 *
 * Stops both timers immediately when the application enters background and evicts removed-host
 * scoped running registrations so a deleted host can never keep a 1Hz interval ticking.
 */

import { evictSetByHost } from './OrbitStoreCacheEviction';

@ObservedV2
export class OrbitLiveClockController {
  @Trace public liveClockSec: number = Math.floor(Date.now() / 1000);
  @Trace public liveClockMin: number = Math.floor(Date.now() / 60000);

  private liveClockTimerId: number = -1;
  private liveClockMinTimerId: number = -1;
  private readonly activeScopedRunningKeys: Set<string> = new Set<string>();

  public isSecondTimerRunning(): boolean {
    return this.liveClockTimerId !== -1;
  }

  public hasScopedRunningRegistrations(): boolean {
    return this.activeScopedRunningKeys.size > 0;
  }

  public setScopedRunningTickActive(scopeKey: string, active: boolean): boolean {
    const cleanKey = scopeKey.trim();
    if (cleanKey.length === 0) {
      return false;
    }
    const hadKey = this.activeScopedRunningKeys.has(cleanKey);
    if (active) {
      if (hadKey) {
        return false;
      }
      this.activeScopedRunningKeys.add(cleanKey);
      return true;
    }
    if (!hadKey) {
      return false;
    }
    this.activeScopedRunningKeys.delete(cleanKey);
    return true;
  }

  public evictHost(hostId: string): boolean {
    return evictSetByHost(this.activeScopedRunningKeys, hostId) > 0;
  }

  private ensureMinuteTimer(nowMs: number, isAppInBackground: boolean): void {
    if (isAppInBackground || this.liveClockMinTimerId !== -1) {
      return;
    }
    const delayMs = Math.max(1000, 60000 - (nowMs % 60000) + 50);
    this.liveClockMinTimerId = setTimeout((): void => {
      this.liveClockMinTimerId = -1;
      const tickMs = Date.now();
      const tickMin = Math.floor(tickMs / 60000);
      if (this.liveClockMin !== tickMin) {
        this.liveClockMin = tickMin;
      }
      this.ensureMinuteTimer(tickMs, false);
    }, delayMs);
  }

  public stopAll(): void {
    this.stopSecondTimer();
    this.stopMinuteTimer();
  }

  private stopSecondTimer(): void {
    if (this.liveClockTimerId !== -1) {
      clearInterval(this.liveClockTimerId);
      this.liveClockTimerId = -1;
    }
  }

  private stopMinuteTimer(): void {
    if (this.liveClockMinTimerId !== -1) {
      clearTimeout(this.liveClockMinTimerId);
      this.liveClockMinTimerId = -1;
    }
  }

  public sync(shouldTickSecond: boolean, isAppInBackground: boolean): void {
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    const nowMin = Math.floor(nowSec / 60);
    if (this.liveClockMin !== nowMin) {
      this.liveClockMin = nowMin;
    }
    if (isAppInBackground) {
      this.stopAll();
      return;
    }
    this.ensureMinuteTimer(nowMs, false);
    if (shouldTickSecond) {
      this.liveClockSec = nowSec;
      if (this.liveClockTimerId === -1) {
        this.liveClockTimerId = setInterval((): void => {
          const tickSec = Math.floor(Date.now() / 1000);
          this.liveClockSec = tickSec;
          const tickMin = Math.floor(tickSec / 60);
          if (this.liveClockMin !== tickMin) {
            this.liveClockMin = tickMin;
          }
        }, 1000);
      }
    } else {
      this.stopSecondTimer();
    }
  }

  public dispose(): void {
    this.stopAll();
    this.activeScopedRunningKeys.clear();
  }
}
