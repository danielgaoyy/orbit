type PasteTarget = {
  readonly modes: { readonly bracketedPasteMode: boolean };
  paste(text: string): void;
};

const targets = new Map<string, PasteTarget>();
const waiting = new Map<string, (target: PasteTarget) => void>();

export function registerPasteTarget(host: string, id: string, target: PasteTarget) {
  const key = JSON.stringify([host, id]);
  targets.set(key, target);
  waiting.get(key)?.(target);
  return () => { if (targets.get(key) === target) targets.delete(key); };
}

/** Never send Enter or terminal control sequences to a shell that cannot quote them. */
export async function pasteForReview(host: string, id: string, text: string) {
  const key = JSON.stringify([host, id]);
  const target = targets.get(key) ?? await new Promise<PasteTarget | undefined>(resolve => {
    const timer = setTimeout(() => {
      if (waiting.get(key) === ready) waiting.delete(key);
      resolve(undefined);
    }, 3000);
    function ready(value: PasteTarget) {
      clearTimeout(timer);
      waiting.delete(key);
      resolve(value);
    }
    waiting.set(key, ready);
  });
  if (!target || /[\x00-\x08\x0b-\x1f\x7f]/.test(text) ||
      (!target.modes.bracketedPasteMode && /[\n\t]/.test(text))) return false;
  target.paste(text);
  return true;
}
