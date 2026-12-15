export function capturePasteScope(
  host: string | null, scope: string,
  current: () => { host: string | null; scope: string },
  alive: () => boolean,
) {
  const valid = () => {
    const live = current();
    return alive() && live.host === host && live.scope === scope;
  };
  return {
    valid,
    async attach<T>(read: () => Promise<T[]>, stage: (item: T) => void) {
      if (!valid()) return false;
      const items = await read();
      for (const item of items) {
        if (!valid()) return false;
        stage(item);
      }
      return items.length > 0;
    },
  };
}
