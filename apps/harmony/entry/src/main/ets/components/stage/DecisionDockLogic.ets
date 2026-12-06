import { QuestionItemDto } from '../../model/OrbitTypes';

@ObservedV2
export class OrbitCustomAnswerDraftModel {
  readonly key: string;
  @Trace text: string = '';

  constructor(key: string) {
    this.key = key;
  }
}

/**
 * Pure helper computing whether every question in a form has at least one selected option
 * or non-empty custom text (never silently auto-filling `options[0]`).
 */
export function areAllQuestionsAnswered(
  scopePrefix: string,
  reqId: string,
  questions: QuestionItemDto[],
  selectedOptions: string[],
  customTextsByQuestionId: Map<string, string>
): boolean {
  if (reqId.length === 0 || questions.length === 0) {
    return false;
  }
  for (let qIdx = 0; qIdx < questions.length; qIdx++) {
    const q = questions[qIdx];
    let hasAnswer = false;
    for (let oIdx = 0; oIdx < q.options.length; oIdx++) {
      const optKey = `${scopePrefix}::${reqId}::${q.id}::${q.options[oIdx]}`;
      if (selectedOptions.indexOf(optKey) >= 0) {
        hasAnswer = true;
        break;
      }
    }
    if (!hasAnswer) {
      const custom = (customTextsByQuestionId.get(q.id) ?? '').trim();
      if (custom.length > 0) {
        hasAnswer = true;
      }
    }
    if (!hasAnswer) {
      return false;
    }
  }
  return true;
}

/**
 * Pure helper updating option selection while strictly enforcing radio semantics for
 * single-select questions (`!isMultiSelect`) even inside multi-question forms.
 */
export function updateQuestionOptionSelection(
  current: string[],
  scopePrefix: string,
  reqId: string,
  questionId: string,
  option: string,
  isMultiSelect: boolean
): string[] {
  const questionPrefix = `${scopePrefix}::${reqId}::${questionId}::`;
  const targetKey = `${questionPrefix}${option}`;
  const out: string[] = [];
  if (isMultiSelect) {
    let removed = false;
    for (let i = 0; i < current.length; i++) {
      if (current[i] === targetKey) {
        removed = true;
      } else {
        out.push(current[i]);
      }
    }
    if (!removed) {
      out.push(targetKey);
    }
    return out;
  }
  // Single-select: toggle off when tapping the already-selected option; otherwise
  // replace any prior selection belonging to this questionId only.
  let wasAlreadySelected: boolean = false;
  for (let i = 0; i < current.length; i++) {
    if (current[i] === targetKey) {
      wasAlreadySelected = true;
    } else if (!current[i].startsWith(questionPrefix)) {
      out.push(current[i]);
    }
  }
  if (!wasAlreadySelected) {
    out.push(targetKey);
  }
  return out;
}

/**
 * Pure helper removing every selected option belonging to a single question within a request.
 */
export function clearQuestionOptionSelection(
  current: string[],
  scopePrefix: string,
  reqId: string,
  questionId: string
): string[] {
  if (current.length === 0) {
    return current;
  }
  const questionPrefix: string = `${scopePrefix}::${reqId}::${questionId}::`;
  const out: string[] = [];
  for (let i = 0; i < current.length; i++) {
    if (!current[i].startsWith(questionPrefix)) {
      out.push(current[i]);
    }
  }
  return out.length === current.length ? current : out;
}

function matchesAnyPrefix(value: string, prefixes: string[]): boolean {
  for (let i = 0; i < prefixes.length; i++) {
    if (value.startsWith(prefixes[i])) {
      return true;
    }
  }
  return false;
}

/**
 * Shared production coordinator owning per-`(hostId, agentId, requestId)` question custom text
 * drafts, option selections, and in-flight submission deduplication across session switches
 * (R3-10 / R4-10 / Nit 1).
 *
 * Lives on `OrbitHarmonyStore` so switching sessions from A -> B -> A while an answer is in-flight
 * or failed NEVER discards A's drafts or selected options; entries are cleared ONLY after daemon
 * Ack confirmation succeeds or when the question leaves authoritative `pendingQuestions` for that
 * specific scope (and is not currently in-flight).
 */
@ObservedV2
export class QuestionDraftCoordinator {
  @Trace public selectedOptions: string[] = [];
  @Trace private submittingRevision: number = 0;
  private readonly customDraftsByKey: Map<string, OrbitCustomAnswerDraftModel> =
    new Map<string, OrbitCustomAnswerDraftModel>();
  private readonly submittingQuestionKeys: Set<string> = new Set<string>();

  public static scopePrefix(hostId: string, agentId: string): string {
    return `${hostId}::${agentId}`;
  }

  public getExistingCustomDraft(
    scopePrefix: string,
    reqId: string,
    qId: string
  ): OrbitCustomAnswerDraftModel | undefined {
    return this.customDraftsByKey.get(`${scopePrefix}::${reqId}::${qId}`);
  }

  public ensureCustomDrafts(
    scopePrefix: string,
    reqId: string,
    questions: QuestionItemDto[]
  ): void {
    if (reqId.length === 0 || questions.length === 0) {
      return;
    }
    const reqPrefix: string = `${scopePrefix}::${reqId}::`;
    for (let i = 0; i < questions.length; i++) {
      const key: string = `${reqPrefix}${questions[i].id}`;
      if (!this.customDraftsByKey.has(key)) {
        this.customDraftsByKey.set(key, new OrbitCustomAnswerDraftModel(key));
      }
    }
  }

  public getOrCreateCustomDraft(
    scopePrefix: string,
    reqId: string,
    qId: string
  ): OrbitCustomAnswerDraftModel {
    const key = `${scopePrefix}::${reqId}::${qId}`;
    let draft = this.customDraftsByKey.get(key);
    if (draft === undefined) {
      draft = new OrbitCustomAnswerDraftModel(key);
      this.customDraftsByKey.set(key, draft);
    }
    return draft;
  }

  public optionSelectionKey(scopePrefix: string, reqId: string, qId: string, opt: string): string {
    return `${scopePrefix}::${reqId}::${qId}::${opt}`;
  }

  public isOptionSelected(scopePrefix: string, reqId: string, qId: string, opt: string): boolean {
    return this.selectedOptions.indexOf(this.optionSelectionKey(scopePrefix, reqId, qId, opt)) >= 0;
  }

  public clearCustomDraft(scopePrefix: string, reqId: string, qId: string): void {
    const draft: OrbitCustomAnswerDraftModel | undefined =
      this.customDraftsByKey.get(`${scopePrefix}::${reqId}::${qId}`);
    if (draft !== undefined && draft.text.length > 0) {
      draft.text = '';
    }
  }

  public clearOptionsForQuestion(scopePrefix: string, reqId: string, qId: string): void {
    const next: string[] = clearQuestionOptionSelection(this.selectedOptions, scopePrefix, reqId, qId);
    if (next !== this.selectedOptions) {
      this.selectedOptions = next;
    }
  }

  public updateCustomDraftText(
    scopePrefix: string,
    reqId: string,
    q: QuestionItemDto,
    text: string
  ): void {
    const draft: OrbitCustomAnswerDraftModel = this.getOrCreateCustomDraft(scopePrefix, reqId, q.id);
    draft.text = text;
    if (!q.is_multi_select && text.trim().length > 0) {
      this.clearOptionsForQuestion(scopePrefix, reqId, q.id);
    }
  }

  public selectOption(
    scopePrefix: string,
    reqId: string,
    q: QuestionItemDto,
    opt: string,
    clearSingleSelectCustom: boolean = false
  ): void {
    this.selectedOptions = updateQuestionOptionSelection(
      this.selectedOptions,
      scopePrefix,
      reqId,
      q.id,
      opt,
      q.is_multi_select
    );
    if (clearSingleSelectCustom && !q.is_multi_select) {
      this.clearCustomDraft(scopePrefix, reqId, q.id);
    }
  }

  /**
   * Side-effect-free readiness check safe to invoke inside `@Computed` / `build()`:
   * reads existing drafts via `Map.get` without inserting new entries or allocating temporary Maps.
   */
  public hasAnsweredAllQuestions(
    scopePrefix: string,
    reqId: string,
    questions: QuestionItemDto[]
  ): boolean {
    if (reqId.length === 0 || questions.length === 0) {
      return false;
    }
    const selected: string[] = this.selectedOptions;
    const reqPrefix: string = `${scopePrefix}::${reqId}::`;
    for (let qIdx = 0; qIdx < questions.length; qIdx++) {
      const q: QuestionItemDto = questions[qIdx];
      const qPrefix: string = `${reqPrefix}${q.id}::`;
      let hasAnswer: boolean = false;
      for (let sIdx = 0; sIdx < selected.length; sIdx++) {
        const entry: string = selected[sIdx];
        if (entry.startsWith(qPrefix) && q.options.indexOf(entry.substring(qPrefix.length)) >= 0) {
          hasAnswer = true;
          break;
        }
      }
      if (!hasAnswer) {
        const draft: OrbitCustomAnswerDraftModel | undefined =
          this.customDraftsByKey.get(`${reqPrefix}${q.id}`);
        if (draft !== undefined && draft.text.trim().length > 0) {
          hasAnswer = true;
        }
      }
      if (!hasAnswer) {
        return false;
      }
    }
    return true;
  }

  public canSubmitQuestionForm(
    scopePrefix: string,
    reqId: string,
    questions: QuestionItemDto[]
  ): boolean {
    return this.hasAnsweredAllQuestions(scopePrefix, reqId, questions);
  }

  public buildFormAnswers(
    scopePrefix: string,
    reqId: string,
    questions: QuestionItemDto[]
  ): string[][] | null {
    if (reqId.length === 0 || questions.length === 0 || !this.hasAnsweredAllQuestions(scopePrefix, reqId, questions)) {
      return null;
    }
    const reqPrefix: string = `${scopePrefix}::${reqId}::`;
    const matrix: string[][] = [];
    for (let qIdx = 0; qIdx < questions.length; qIdx++) {
      const q = questions[qIdx];
      const chosen: string[] = [];
      for (let oIdx = 0; oIdx < q.options.length; oIdx++) {
        const opt = q.options[oIdx];
        if (this.isOptionSelected(scopePrefix, reqId, q.id, opt)) {
          chosen.push(opt);
        }
      }
      const draft: OrbitCustomAnswerDraftModel | undefined =
        this.customDraftsByKey.get(`${reqPrefix}${q.id}`);
      const custom: string = draft !== undefined ? draft.text.trim() : '';
      if (custom.length > 0 && (q.is_multi_select || chosen.length === 0)) {
        chosen.push(custom);
      }
      if (chosen.length === 0) {
        return null;
      }
      matrix.push(chosen);
    }
    return matrix;
  }

  public isSubmitting(scopePrefix: string, reqId: string): boolean {
    if (this.submittingRevision < 0) {
      return false;
    }
    return this.submittingQuestionKeys.has(`${scopePrefix}::${reqId}`);
  }

  public clearForRequest(scopePrefix: string, reqId: string): void {
    const prefix = `${scopePrefix}::${reqId}::`;
    const toDelete: string[] = [];
    this.customDraftsByKey.forEach((_val: OrbitCustomAnswerDraftModel, k: string): void => {
      if (k.startsWith(prefix)) {
        toDelete.push(k);
      }
    });
    for (let i = 0; i < toDelete.length; i++) {
      this.customDraftsByKey.delete(toDelete[i]);
    }
    if (this.selectedOptions.length > 0) {
      const nextSel: string[] = [];
      for (let i = 0; i < this.selectedOptions.length; i++) {
        if (!this.selectedOptions[i].startsWith(prefix)) {
          nextSel.push(this.selectedOptions[i]);
        }
      }
      if (nextSel.length !== this.selectedOptions.length) {
        this.selectedOptions = nextSel;
      }
    }
  }

  /**
   * Prunes drafts & selections ONLY for resolved requests inside `scopePrefix`, leaving all other
   * sessions' pending/in-flight/failed drafts untouched across session switches (R4-10).
   */
  public pruneResolvedInScope(scopePrefix: string, activeRequestIds: Set<string>): void {
    const scopeHead: string = `${scopePrefix}::`;
    const keepPrefixes: string[] = [];
    activeRequestIds.forEach((reqId: string): void => {
      if (reqId.length > 0) {
        keepPrefixes.push(`${scopeHead}${reqId}::`);
      }
    });
    this.submittingQuestionKeys.forEach((submitKey: string): void => {
      if (submitKey.startsWith(scopeHead)) {
        const prefix: string = `${submitKey}::`;
        if (keepPrefixes.indexOf(prefix) < 0) {
          keepPrefixes.push(prefix);
        }
      }
    });

    const staleDraftKeys: string[] = [];
    this.customDraftsByKey.forEach((_val: OrbitCustomAnswerDraftModel, k: string): void => {
      if (!k.startsWith(scopeHead)) {
        return;
      }
      if (!matchesAnyPrefix(k, keepPrefixes)) {
        staleDraftKeys.push(k);
      }
    });
    for (let i = 0; i < staleDraftKeys.length; i++) {
      this.customDraftsByKey.delete(staleDraftKeys[i]);
    }

    if (this.selectedOptions.length > 0) {
      const retained: string[] = [];
      for (let i = 0; i < this.selectedOptions.length; i++) {
        const key: string = this.selectedOptions[i];
        if (!key.startsWith(scopeHead) || matchesAnyPrefix(key, keepPrefixes)) {
          retained.push(key);
        }
      }
      if (retained.length !== this.selectedOptions.length) {
        this.selectedOptions = retained;
      }
    }
  }

  public async submitAnswer(
    scopePrefix: string,
    reqId: string,
    answers: string[][],
    submitFn: (requestId: string, payload: string[][]) => Promise<boolean>
  ): Promise<boolean> {
    if (reqId.length === 0 || answers.length === 0) {
      return false;
    }
    const submitKey = `${scopePrefix}::${reqId}`;
    if (this.submittingQuestionKeys.has(submitKey)) {
      return false;
    }
    this.submittingQuestionKeys.add(submitKey);
    this.submittingRevision += 1;
    try {
      let ok = false;
      try {
        ok = await submitFn(reqId, answers);
      } catch (_err) {
        ok = false;
      }
      if (ok) {
        this.clearForRequest(scopePrefix, reqId);
      }
      return ok;
    } finally {
      this.submittingQuestionKeys.delete(submitKey);
      this.submittingRevision += 1;
    }
  }
}
