type PasteTarget = {
  readonly modes: { readonly bracketedPasteMode: boolean };
  paste(text: string): Promise<void> | void;
};

const targets = new Map<string, PasteTarget>();
const waiting = new Map<string, (target: PasteTarget) => void>();
const queues = new Map<string, Promise<void>>();

export function registerPasteTarget(host: string, id: string, target: PasteTarget) {
  const key = JSON.stringify([host, id]);
  targets.set(key, target);
  waiting.get(key)?.(target);
  return () => { if (targets.get(key) === target) targets.delete(key); };
}

export function encodeTerminalPaste(text: string, bracketed: boolean) {
  const data = text.replace(/\r?\n/g, "\r");
  return bracketed ? "\x1b[200~" + data + "\x1b[201~" : data;
}

// Serialize writes and mounting waits together. Recheck identity and live
// bracketed mode only when this request reaches the front of its queue.
export function pasteForReview(host: string, id: string, text: string,
  valid: () => boolean = () => true, confirmUnsafe?: () => boolean) {
  const key = JSON.stringify([host, id]);
  const original = targets.get(key);
  const result = (queues.get(key) ?? Promise.resolve()).then(async () => {
    if (!valid() || /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/.test(text)) return false;
    const target = original ?? targets.get(key) ?? await new Promise<PasteTarget | undefined>(resolve => {
      const timer = setTimeout(() => {
        waiting.delete(key);
        resolve(undefined);
      }, 3000);
      waiting.set(key, value => {
        clearTimeout(timer);
        waiting.delete(key);
        resolve(value);
      });
    });
    if (!target || targets.get(key) !== target || !valid()) return false;
    if (!target.modes.bracketedPasteMode && /[\r\n\t]/.test(text) && !confirmUnsafe?.()) return false;
    if (!valid() || targets.get(key) !== target) return false;
    await target.paste(text);
    return true;
  });
  const tail = result.then(() => {}, () => {}).finally(() => {
    if (queues.get(key) === tail) queues.delete(key);
  });
  queues.set(key, tail);
  return result;
}
