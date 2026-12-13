/**
 * Composer voice-dictation state & lifecycle controller.
 *
 * Isolates CoreSpeechKit interaction, scope-mismatch protection, elapsed timer, and
 * background cancellation so backgrounding the app never leaves the mic or 1Hz interval active.
 */

import { common } from '@kit.AbilityKit';
import { OrbitHapticPreset } from '../OrbitDeviceBridge';
import { orbitLogWarn } from '../OrbitLogger';
import { OrbitVoiceErrorKey, OrbitVoiceInputController } from '../OrbitVoiceInput';

export interface OrbitVoiceDictationHost {
  getSelectedHostId(): string;
  getSelectedAgentId(): string;
  getActiveDraftScopeKey(): string;
  appendTranscriptToComposer(text: string): void;
  triggerHapticPreset(preset: OrbitHapticPreset): void;
  showToastResource(res: Resource, isError: boolean, detail?: string): void;
}

@ObservedV2
export class OrbitVoiceDictationController {
  @Trace public isVoiceRecording: boolean = false;
  @Trace public voiceInterimTranscript: string = '';
  @Trace public voiceElapsedSeconds: number = 0;

  private readonly host: OrbitVoiceDictationHost;
  private readonly voiceInput: OrbitVoiceInputController = new OrbitVoiceInputController();
  private voiceTimerId: number = -1;
  private voiceSessionSeq: number = 0;
  private voiceFinalDeliveredSeq: number = 0;
  private voiceOriginHostId: string = '';
  private voiceOriginAgentId: string = '';
  private voiceOriginScopeKey: string = '';

  constructor(host: OrbitVoiceDictationHost) {
    this.host = host;
  }

  private voiceErrorKeyToResource(key: OrbitVoiceErrorKey): Resource {
    if (key === 'voice_permission_denied') {
      return $r('app.string.voice_permission_denied');
    }
    if (key === 'voice_interrupted') {
      return $r('app.string.voice_interrupted');
    }
    return $r('app.string.voice_unavailable');
  }

  private clearOriginScope(): void {
    this.voiceOriginHostId = '';
    this.voiceOriginAgentId = '';
    this.voiceOriginScopeKey = '';
  }

  private resetRecordingVisualState(): void {
    this.stopVoiceTimer();
    this.isVoiceRecording = false;
    this.voiceInterimTranscript = '';
    this.clearOriginScope();
  }

  private isScopeMatching(originHostId: string, originAgentId: string, originScopeKey: string): boolean {
    return (
      this.host.getSelectedHostId() === originHostId &&
      this.host.getSelectedAgentId() === originAgentId &&
      this.host.getActiveDraftScopeKey() === originScopeKey
    );
  }

  public start(context: common.Context | undefined): void {
    if (this.isVoiceRecording) {
      this.finish();
      return;
    }
    const originHostId = this.host.getSelectedHostId();
    const originAgentId = this.host.getSelectedAgentId();
    const originScopeKey = this.host.getActiveDraftScopeKey();
    this.voiceSessionSeq += 1;
    const myVoiceSeq = this.voiceSessionSeq;
    this.voiceOriginHostId = originHostId;
    this.voiceOriginAgentId = originAgentId;
    this.voiceOriginScopeKey = originScopeKey;
    let handledErrorKey = false;
    const isOriginScopeCurrent = (): boolean => {
      return (
        myVoiceSeq === this.voiceSessionSeq &&
        this.isScopeMatching(originHostId, originAgentId, originScopeKey)
      );
    };
    this.voiceInterimTranscript = '';
    this.voiceElapsedSeconds = 0;
    this.host.triggerHapticPreset('action');
    this.voiceInput.start(context, {
      onPartialResult: (partial: string): void => {
        if (!isOriginScopeCurrent()) {
          return;
        }
        this.voiceInterimTranscript = partial;
      },
      onFinalResult: (finalText: string): void => {
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        this.voiceFinalDeliveredSeq = myVoiceSeq;
        const scopeMatches = isOriginScopeCurrent();
        this.resetRecordingVisualState();
        if (!scopeMatches) {
          return;
        }
        const clean = finalText.trim();
        if (clean.length > 0) {
          this.host.appendTranscriptToComposer(clean);
          this.host.triggerHapticPreset('selection');
        }
      },
      onStateChanged: (recording: boolean): void => {
        if (recording && !isOriginScopeCurrent()) {
          this.voiceSessionSeq += 1;
          this.voiceInput.cancel();
          this.resetRecordingVisualState();
          return;
        }
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        this.isVoiceRecording = recording;
        if (recording) {
          this.startVoiceTimer();
        } else {
          this.stopVoiceTimer();
        }
      },
      onErrorKey: (key: OrbitVoiceErrorKey, message: string): void => {
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        handledErrorKey = true;
        this.resetRecordingVisualState();
        this.host.showToastResource(this.voiceErrorKeyToResource(key), true, message);
      },
      onError: (msg: string): void => {
        const alreadyHandled = handledErrorKey;
        handledErrorKey = false;
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        this.resetRecordingVisualState();
        if (!alreadyHandled) {
          this.host.showToastResource($r('app.string.voice_unavailable'), true, msg);
        }
      }
    }).catch((err: Object): void => {
      if (myVoiceSeq === this.voiceSessionSeq) {
        this.resetRecordingVisualState();
      }
      orbitLogWarn('OrbitVoiceDictation', 'start error', err);
    });
  }

  public finish(): void {
    this.stopVoiceTimer();
    this.isVoiceRecording = false;
    if (this.voiceInput.requestFinishGraceful(1200)) {
      this.host.triggerHapticPreset('selection');
      return;
    }
    const scopeMatches =
      this.voiceOriginScopeKey.length === 0 ||
      this.isScopeMatching(this.voiceOriginHostId, this.voiceOriginAgentId, this.voiceOriginScopeKey);
    const alreadyDelivered = this.voiceFinalDeliveredSeq === this.voiceSessionSeq;
    const pending = this.voiceInput.finish().trim();
    const fallbackInterim = alreadyDelivered ? '' : this.voiceInterimTranscript.trim();
    const candidate = pending.length > 0 ? pending : fallbackInterim;
    this.voiceFinalDeliveredSeq = this.voiceSessionSeq;
    this.clearOriginScope();
    this.voiceInterimTranscript = '';
    if (scopeMatches && candidate.length > 0) {
      this.host.appendTranscriptToComposer(candidate);
      this.host.triggerHapticPreset('action');
    }
  }

  public cancel(triggerHaptic: boolean = true): void {
    this.voiceSessionSeq += 1;
    this.voiceInput.cancel();
    this.resetRecordingVisualState();
    this.voiceElapsedSeconds = 0;
    if (triggerHaptic) {
      this.host.triggerHapticPreset('selection');
    }
  }

  public isActive(): boolean {
    return this.isVoiceRecording || this.voiceInput.isActive() || this.voiceOriginScopeKey.length > 0;
  }

  public stopOnBackground(): void {
    if (this.isVoiceRecording || this.voiceTimerId !== -1 || this.voiceInterimTranscript.length > 0) {
      this.cancel(false);
    }
  }

  public dispose(): void {
    this.cancel(false);
  }

  private startVoiceTimer(): void {
    this.stopVoiceTimer();
    this.voiceElapsedSeconds = 0;
    this.voiceTimerId = setInterval((): void => {
      this.voiceElapsedSeconds += 1;
    }, 1000);
  }

  private stopVoiceTimer(): void {
    if (this.voiceTimerId !== -1) {
      clearInterval(this.voiceTimerId);
      this.voiceTimerId = -1;
    }
  }
}
