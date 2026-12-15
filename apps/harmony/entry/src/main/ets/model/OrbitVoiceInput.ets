import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { speechRecognizer } from '@kit.CoreSpeechKit';
import { i18n } from '@kit.LocalizationKit';
import { orbitLogWarn } from './OrbitLogger';

export type OrbitVoiceErrorKey =
  | 'voice_permission_denied'
  | 'voice_unavailable'
  | 'voice_interrupted';

export interface OrbitVoiceCallbacks {
  onPartialResult: (text: string) => void;
  onFinalResult: (text: string) => void;
  onStateChanged: (recording: boolean) => void;
  onError: (message: string) => void;
  onPermissionDenied?: () => void;
  onErrorKey?: (key: OrbitVoiceErrorKey, message: string) => void;
}

function mapRawLanguageToRecognizerLocale(raw: string): string {
  const lower = raw.trim().toLowerCase();
  if (lower.startsWith('zh')) {
    return 'zh-CN';
  }
  if (lower.startsWith('ja')) {
    return 'ja-JP';
  }
  if (lower.startsWith('en')) {
    return 'en-US';
  }
  return '';
}

export function resolveVoiceRecognizerLocale(): string {
  try {
    if (canIUse('SystemCapability.Global.I18n')) {
      const appMapped = mapRawLanguageToRecognizerLocale(i18n.System.getAppPreferredLanguage());
      if (appMapped.length > 0) {
        return appMapped;
      }
      const sysMapped = mapRawLanguageToRecognizerLocale(i18n.System.getSystemLanguage());
      if (sysMapped.length > 0) {
        return sysMapped;
      }
    }
  } catch (_err) {
    // Fall back to default zh-CN engine locale.
  }
  return 'zh-CN';
}

function resolveVoiceErrorResource(key: OrbitVoiceErrorKey): Resource {
  if (key === 'voice_permission_denied') {
    return $r('app.string.voice_permission_denied');
  }
  if (key === 'voice_interrupted') {
    return $r('app.string.voice_interrupted');
  }
  return $r('app.string.voice_unavailable');
}

export function resolveVoiceErrorMessage(
  context: common.Context | undefined,
  key: OrbitVoiceErrorKey
): string {
  if (context !== undefined) {
    try {
      const text = context.resourceManager.getStringSync(resolveVoiceErrorResource(key).id);
      if (typeof text === 'string' && text.trim().length > 0) {
        return text.trim();
      }
    } catch (_err) {
      try {
        const byName = context.resourceManager.getStringByNameSync(key);
        if (typeof byName === 'string' && byName.trim().length > 0) {
          return byName.trim();
        }
      } catch (_nameErr) {
        // Fall through to returning the canonical resource key.
      }
    }
  }
  return key;
}

function emitVoiceError(
  context: common.Context | undefined,
  callbacks: OrbitVoiceCallbacks,
  key: OrbitVoiceErrorKey,
  overrideMessage?: string
): void {
  const trimmed = overrideMessage !== undefined ? overrideMessage.trim() : '';
  const message = trimmed.length > 0 ? trimmed : resolveVoiceErrorMessage(context, key);
  if (callbacks.onErrorKey !== undefined) {
    callbacks.onErrorKey(key, message);
  }
  callbacks.onError(message);
}

/**
 * Opens the system half-modal permission setting sheet for microphone recovery after a prior
 * user denial (`dialogShownResults[0] === false`).
 */
export async function requestVoicePermissionOnSetting(
  context: common.Context | undefined
): Promise<boolean> {
  if (context === undefined) {
    return false;
  }
  try {
    const atManager = abilityAccessCtrl.createAtManager();
    const perms: Array<Permissions> = ['ohos.permission.MICROPHONE'];
    const statuses = await atManager.requestPermissionOnSetting(context, perms);
    return (
      statuses.length > 0 &&
      statuses[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED
    );
  } catch (err) {
    orbitLogWarn('OrbitVoice', 'requestPermissionOnSetting failed', err as Object);
    return false;
  }
}

export class OrbitVoiceInputController {
  private engine: speechRecognizer.SpeechRecognitionEngine | null = null;
  private activeSessionId: string = '';
  private isListening: boolean = false;
  private isStarting: boolean = false;
  private latestTranscript: string = '';
  private finalDeliveredForSession: string = '';
  private startGeneration: number = 0;
  private sessionCounter: number = 0;

  public isActive(): boolean {
    return this.isStarting || this.isListening;
  }

  private activeCallbacks: OrbitVoiceCallbacks | null = null;
  private finishFallbackTimerId: number = -1;

  private clearFinishFallbackTimer(): void {
    if (this.finishFallbackTimerId !== -1) {
      clearTimeout(this.finishFallbackTimerId);
      this.finishFallbackTimerId = -1;
    }
  }

  private consumeFinalTranscript(sessionId: string): string {
    if (sessionId.length === 0 || this.finalDeliveredForSession === sessionId) {
      return '';
    }
    this.finalDeliveredForSession = sessionId;
    const text = this.latestTranscript;
    this.latestTranscript = '';
    return text;
  }

  private async createEngineWithLocaleFallback(
    preferredLocale: string
  ): Promise<speechRecognizer.SpeechRecognitionEngine> {
    const extraInit: Record<string, Object> = {
      'locate': 'CN',
      'recognizerMode': 'short'
    };
    const primaryParams: speechRecognizer.CreateEngineParams = {
      language: preferredLocale,
      online: 1,
      extraParams: extraInit
    };
    try {
      return await speechRecognizer.createEngine(primaryParams);
    } catch (primaryErr) {
      if (preferredLocale === 'zh-CN') {
        throw primaryErr as Error;
      }
      orbitLogWarn(
        'OrbitVoice',
        `SpeechRecognizer rejected locale ${preferredLocale}; falling back to zh-CN`,
        primaryErr as Object
      );
      const fallbackParams: speechRecognizer.CreateEngineParams = {
        language: 'zh-CN',
        online: 1,
        extraParams: extraInit
      };
      try {
        return await speechRecognizer.createEngine(fallbackParams);
      } catch (fallbackErr) {
        throw fallbackErr as Error;
      }
    }
  }

  private shutdownOrphanEngine(eng: speechRecognizer.SpeechRecognitionEngine): void {
    try {
      eng.shutdown();
    } catch (err) {
      orbitLogWarn('OrbitVoice', 'Orphan SpeechRecognizer shutdown warning', err as Object);
    }
  }

  public async start(
    context: common.Context | undefined,
    callbacks: OrbitVoiceCallbacks
  ): Promise<boolean> {
    if (this.isStarting || this.isListening) {
      return false;
    }
    if (!canIUse('SystemCapability.AI.SpeechRecognizer')) {
      emitVoiceError(context, callbacks, 'voice_unavailable');
      return false;
    }
    if (context === undefined) {
      emitVoiceError(context, callbacks, 'voice_unavailable');
      return false;
    }

    this.isStarting = true;
    this.startGeneration += 1;
    const myGeneration = this.startGeneration;

    try {
      // Request runtime microphone permission cleanly, offering settings recovery when previously denied.
      let granted = false;
      try {
        const atManager = abilityAccessCtrl.createAtManager();
        const perms: Array<Permissions> = ['ohos.permission.MICROPHONE'];
        const grantRes = await atManager.requestPermissionsFromUser(context, perms);
        if (myGeneration !== this.startGeneration) {
          return false;
        }
        granted =
          grantRes.authResults.length > 0 &&
          grantRes.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
        if (!granted) {
          const dialogSuppressed =
            grantRes.dialogShownResults !== undefined &&
            grantRes.dialogShownResults.length > 0 &&
            grantRes.dialogShownResults[0] === false;
          if (dialogSuppressed) {
            granted = await requestVoicePermissionOnSetting(context);
            if (myGeneration !== this.startGeneration) {
              return false;
            }
          }
        }
      } catch (err) {
        orbitLogWarn('OrbitVoice', 'Microphone permission check failed', err as Object);
        if (myGeneration === this.startGeneration) {
          if (callbacks.onPermissionDenied !== undefined) {
            callbacks.onPermissionDenied();
          }
          emitVoiceError(context, callbacks, 'voice_permission_denied');
        }
        return false;
      }

      if (!granted) {
        if (callbacks.onPermissionDenied !== undefined) {
          callbacks.onPermissionDenied();
        }
        emitVoiceError(context, callbacks, 'voice_permission_denied');
        return false;
      }

      // Release any lingering previous engine before creating a fresh one.
      this.cleanupEngine();

      try {
        const preferredLocale = resolveVoiceRecognizerLocale();
        const eng = await this.createEngineWithLocaleFallback(preferredLocale);
        if (myGeneration !== this.startGeneration) {
          this.shutdownOrphanEngine(eng);
          return false;
        }

        this.sessionCounter += 1;
        const mySessionId = `orbit_voice_${Date.now()}_${this.sessionCounter}`;
        this.engine = eng;
        this.clearFinishFallbackTimer();
        this.activeCallbacks = callbacks;
        this.latestTranscript = '';
        this.finalDeliveredForSession = '';
        this.activeSessionId = mySessionId;

        const listener: speechRecognizer.RecognitionListener = {
          onStart: (_sessionId: string, _eventMessage: string): void => {
            if (
              mySessionId !== this.activeSessionId ||
              this.finalDeliveredForSession === mySessionId
            ) {
              return;
            }
            if (!this.isListening) {
              this.isListening = true;
              callbacks.onStateChanged(true);
            }
          },
          onEvent: (_sessionId: string, _eventCode: number, _eventMessage: string): void => {
            // Informational audio level / VAD event
          },
          onResult: (_sessionId: string, result: speechRecognizer.SpeechRecognitionResult): void => {
            if (mySessionId !== this.activeSessionId) {
              return;
            }
            const text = result.result !== undefined ? result.result.trim() : '';
            if (text.length > 0 && this.finalDeliveredForSession !== mySessionId) {
              this.latestTranscript = text;
              callbacks.onPartialResult(text);
            }
            if (result.isLast) {
              this.clearFinishFallbackTimer();
              this.isListening = false;
              callbacks.onStateChanged(false);
              const finalVal = this.consumeFinalTranscript(mySessionId);
              if (finalVal.length > 0) {
                callbacks.onFinalResult(finalVal);
              }
            }
          },
          onComplete: (_sessionId: string, _eventMessage: string): void => {
            if (mySessionId !== this.activeSessionId) {
              return;
            }
            this.clearFinishFallbackTimer();
            this.isListening = false;
            callbacks.onStateChanged(false);
            const finalVal = this.consumeFinalTranscript(mySessionId);
            if (finalVal.length > 0) {
              callbacks.onFinalResult(finalVal);
            }
            this.cleanupEngine();
          },
          onError: (_sessionId: string, _errorCode: number, errorMessage: string): void => {
            if (mySessionId !== this.activeSessionId) {
              return;
            }
            this.clearFinishFallbackTimer();
            const alreadyDelivered = this.finalDeliveredForSession === mySessionId;
            this.isListening = false;
            callbacks.onStateChanged(false);
            this.cleanupEngine();
            if (!alreadyDelivered) {
              emitVoiceError(context, callbacks, 'voice_interrupted', errorMessage);
            }
          }
        };

        eng.setListener(listener);

        const audioInfo: speechRecognizer.AudioInfo = {
          audioType: 'pcm',
          sampleRate: 16000,
          soundChannel: 1,
          sampleBit: 16
        };
        const extraStart: Record<string, Object> = {
          'recognitionMode': 0,
          'vadBegin': 2000,
          'vadEnd': 3000,
          'maxAudioDuration': 60000
        };
        const startParams: speechRecognizer.StartParams = {
          sessionId: mySessionId,
          audioInfo: audioInfo,
          extraParams: extraStart
        };
        eng.startListening(startParams);
        if (!this.isListening) {
          this.isListening = true;
          callbacks.onStateChanged(true);
        }
        return true;
      } catch (err) {
        orbitLogWarn('OrbitVoice', 'SpeechRecognizer start failed', err as Object);
        this.isListening = false;
        callbacks.onStateChanged(false);
        this.cleanupEngine();
        emitVoiceError(context, callbacks, 'voice_unavailable');
        return false;
      }
    } finally {
      if (myGeneration === this.startGeneration) {
        this.isStarting = false;
      }
    }
  }

  /**
   * Signals CoreSpeechKit to end audio capture while keeping `finalDeliveredForSession` open
   * until `onResult(isLast: true)` / `onComplete` flushes trailing buffered words (with a bounded
   * fallback timer so slow/silent finishes never stall the composer).
   */
  public requestFinishGraceful(fallbackTimeoutMs: number = 1200): boolean {
    const sessionId = this.activeSessionId;
    if (
      this.engine === null ||
      sessionId.length === 0 ||
      this.finalDeliveredForSession === sessionId
    ) {
      return false;
    }
    this.isListening = false;
    this.clearFinishFallbackTimer();
    try {
      this.engine.finish(sessionId);
    } catch (err) {
      orbitLogWarn('OrbitVoice', 'SpeechRecognizer finish warning', err as Object);
      return false;
    }
    const capturedSessionId = sessionId;
    const capturedCallbacks = this.activeCallbacks;
    this.finishFallbackTimerId = setTimeout((): void => {
      this.finishFallbackTimerId = -1;
      if (this.activeSessionId !== capturedSessionId) {
        return;
      }
      const finalVal = this.consumeFinalTranscript(capturedSessionId);
      if (capturedCallbacks !== null) {
        capturedCallbacks.onStateChanged(false);
        if (finalVal.length > 0) {
          capturedCallbacks.onFinalResult(finalVal);
        }
      }
      this.cleanupEngine();
    }, Math.max(200, fallbackTimeoutMs));
    return true;
  }

  public finish(): string {
    this.clearFinishFallbackTimer();
    const sessionId = this.activeSessionId;
    const transcript = this.consumeFinalTranscript(sessionId);
    if (this.engine !== null && sessionId.length > 0) {
      try {
        this.engine.finish(sessionId);
      } catch (err) {
        orbitLogWarn('OrbitVoice', 'SpeechRecognizer finish warning', err as Object);
      }
    }
    this.isListening = false;
    this.cleanupEngine();
    return transcript;
  }

  public cancel(): void {
    this.clearFinishFallbackTimer();
    this.startGeneration += 1;
    this.isStarting = false;
    if (this.activeSessionId.length > 0) {
      this.finalDeliveredForSession = this.activeSessionId;
    }
    if (this.engine !== null && this.activeSessionId.length > 0) {
      try {
        this.engine.cancel(this.activeSessionId);
      } catch (err) {
        orbitLogWarn('OrbitVoice', 'SpeechRecognizer cancel warning', err as Object);
      }
    }
    this.latestTranscript = '';
    this.isListening = false;
    this.cleanupEngine();
  }

  private cleanupEngine(): void {
    this.clearFinishFallbackTimer();
    this.activeCallbacks = null;
    if (this.engine !== null) {
      try {
        this.engine.shutdown();
      } catch (err) {
        orbitLogWarn('OrbitVoice', 'SpeechRecognizer shutdown warning', err as Object);
      }
      this.engine = null;
    }
    this.activeSessionId = '';
  }
}
