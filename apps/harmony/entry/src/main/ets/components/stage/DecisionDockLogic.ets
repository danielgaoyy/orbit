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
  // Single-select: replace any prior selection belonging to this questionId only.
  for (let i = 0; i < current.length; i++) {
    if (!current[i].startsWith(questionPrefix)) {
      out.push(current[i]);
    }
  }
  out.push(targetKey);
  return out;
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
  private readonly customDraftsByKey: Map<string, OrbitCustomAnswerDraftModel> =
    new Map<string, OrbitCustomAnswerDraftModel>();
  private readonly submittingQuestionKeys: Set<string> = new Set<string>();

  public static scopePrefix(hostId: string, agentId: string): string {
    return `${hostId}::${agentId}`;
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

  public selectOption(
    scopePrefix: string,
    reqId: string,
    q: QuestionItemDto,
    opt: string
  ): void {
    this.selectedOptions = updateQuestionOptionSelection(
      this.selectedOptions,
      scopePrefix,
      reqId,
      q.id,
      opt,
      q.is_multi_select
    );
  }

  public canSubmitQuestionForm(
    scopePrefix: string,
    reqId: string,
    questions: QuestionItemDto[]
  ): boolean {
    const customTexts: Map<string, string> = new Map<string, string>();
    for (let i = 0; i < questions.length; i++) {
      const q = questions[i];
      const draft = this.getOrCreateCustomDraft(scopePrefix, reqId, q.id);
      customTexts.set(q.id, draft.text);
    }
    return areAllQuestionsAnswered(
      scopePrefix,
      reqId,
      questions,
      this.selectedOptions,
      customTexts
    );
  }

  public buildFormAnswers(
    scopePrefix: string,
    reqId: string,
    questions: QuestionItemDto[]
  ): string[][] | null {
    if (reqId.length === 0 || questions.length === 0 || !this.canSubmitQuestionForm(scopePrefix, reqId, questions)) {
      return null;
    }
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
      const draft = this.getOrCreateCustomDraft(scopePrefix, reqId, q.id);
      const custom = draft.text.trim();
      if (custom.length > 0) {
        if (!q.is_multi_select && chosen.length === 0) {
          chosen.push(custom);
        } else if (q.is_multi_select) {
          chosen.push(custom);
        } else if (chosen.length === 0) {
          chosen.push(custom);
        }
      }
      if (chosen.length === 0) {
        return null;
      }
      matrix.push(chosen);
    }
    return matrix;
  }

  public isSubmitting(scopePrefix: string, reqId: string): boolean {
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
    const scopeHead = `${scopePrefix}::`;
    const activePrefixes: Set<string> = new Set<string>();
    activeRequestIds.forEach((reqId: string): void => {
      if (reqId.length > 0) {
        activePrefixes.add(`${scopeHead}${reqId}::`);
      }
    });
    const inFlightPrefixes: Set<string> = new Set<string>();
    this.submittingQuestionKeys.forEach((submitKey: string): void => {
      if (submitKey.startsWith(scopeHead)) {
        inFlightPrefixes.add(`${submitKey}::`);
      }
    });

    const staleDraftKeys: string[] = [];
    this.customDraftsByKey.forEach((_val: OrbitCustomAnswerDraftModel, k: string): void => {
      if (!k.startsWith(scopeHead)) {
        return;
      }
      let keep = false;
      activePrefixes.forEach((prefix: string): void => {
        if (k.startsWith(prefix)) {
          keep = true;
        }
      });
      if (!keep) {
        inFlightPrefixes.forEach((prefix: string): void => {
          if (k.startsWith(prefix)) {
            keep = true;
          }
        });
      }
      if (!keep) {
        staleDraftKeys.push(k);
      }
    });
    for (let i = 0; i < staleDraftKeys.length; i++) {
      this.customDraftsByKey.delete(staleDraftKeys[i]);
    }

    if (this.selectedOptions.length > 0) {
      const retained: string[] = [];
      for (let i = 0; i < this.selectedOptions.length; i++) {
        const key = this.selectedOptions[i];
        if (!key.startsWith(scopeHead)) {
          retained.push(key);
          continue;
        }
        let keep = false;
        activePrefixes.forEach((prefix: string): void => {
          if (key.startsWith(prefix)) {
            keep = true;
          }
        });
        if (!keep) {
          inFlightPrefixes.forEach((prefix: string): void => {
            if (key.startsWith(prefix)) {
              keep = true;
            }
          });
        }
        if (keep) {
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
    }
  }
}
