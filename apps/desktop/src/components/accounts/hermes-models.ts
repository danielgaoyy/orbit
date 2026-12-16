// ACP model ids are opaque on the wire. Group for display only, keeping the original
// id for session/set_model (including custom endpoints and colon-bearing model tags).
export function hermesSource(id: string) {
  return /^(custom:[^:]+|[^:]+):.+/.exec(id)?.[1] ?? "";
}

export const HERMES_LOGINS = [
  { id: "openai-codex", name: "ChatGPT · Codex", key: false },
  { id: "nous", name: "Nous Portal", key: false },
  { id: "openrouter", name: "OpenRouter", key: true },
  { id: "openai-api", name: "OpenAI", key: true },
  { id: "anthropic", name: "Anthropic", key: true },
  { id: "deepseek", name: "DeepSeek", key: true },
];

export function hermesSources(models: readonly { id: string }[]) {
  const sources = new Set(models.map((m) => hermesSource(m.id)));
  sources.delete("");
  return [...sources].map((value) => ({
    value,
    label: HERMES_LOGINS.find((item) => item.id === value)?.name ?? value,
  }));
}
