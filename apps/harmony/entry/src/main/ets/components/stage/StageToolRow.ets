import {
  AgentCardDto,
  DiffLineDto,
  SessionSubagentEntryDto,
  ToolStepDescriptorDto,
  resolveScopedCwd,
  stripWorkspacePrefix
} from '../../model/OrbitTypes';
import { OrbitTimelineItemModel } from '../../model/viewmodels/OrbitStageModels';
import { OrbitHarmonyStore } from '../../model/OrbitHarmonyStore';
import {
  ORBIT_COLOR,
  OrbitTextModifier,
  OrbitTokens,
  orbitButtonMeta,
  orbitSpanMonoFont,
  orbitTextMeta,
  orbitTextMono
} from '../../theme/OrbitTokens';
import { OrbitCopyIconButton, OrbitDisclosureChevron, OrbitIcon } from '../common/OrbitCommonControls';
import {
  handleOrbitHorizontalDidScroll,
  handleOrbitHorizontalScrollTouch,
  handleOrbitHorizontalWillScroll
} from '../shell/DrawerGestureLogic';
import { formatElapsedDurationSec } from './StageFoldLogic';

export const TRACE_ICON_SLOT_VP: number = 16;
export const TRACE_HEADER_ROW_MIN_HEIGHT_VP: number = OrbitTokens.CONTROL_PILL_SM; // 28vp: fold disclosure & agent card headers
export const TRACE_CHILD_ROW_MIN_HEIGHT_VP: number = 24;                           // 24vp: compact inner trace steps (10vp visual text gap)

export interface ToolStepIconSpec {
  isSymbol: boolean;
  resource: Resource;
}

const ICON_SPEC_SHELL: ToolStepIconSpec = {
  isSymbol: false,
  resource: $r('app.media.ic_lucide_terminal')
};
const ICON_SPEC_SUBAGENT: ToolStepIconSpec = {
  isSymbol: false,
  resource: $r('app.media.ic_lucide_git_branch')
};
const ICON_SPEC_MCP: ToolStepIconSpec = {
  isSymbol: false,
  resource: $r('app.media.ic_lucide_plug')
};
const ICON_SPEC_FILE_READ: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.doc_text')
};
const ICON_SPEC_FILE_EDIT: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.doc_plaintext_and_pencil')
};
const ICON_SPEC_FILE_CREATE: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.notepad_badge_plus')
};
const ICON_SPEC_SEARCH_FILES: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.doc_text_badge_magnifyingglass')
};
const ICON_SPEC_SEARCH_TEXT: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.magnifyingglass')
};
const ICON_SPEC_WEB: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.website')
};
const ICON_SPEC_TIMER: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.timer')
};
const ICON_SPEC_MESSAGE: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.line_message')
};
const ICON_SPEC_PLAN: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.list_checkmark')
};
const ICON_SPEC_GENERIC: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.wrench_and_screwdriver')
};
const ICON_SPEC_FILE_LINK: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.doc_text_badge_arrow_right')
};
const ICON_SPEC_LINK_CHEVRON: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.chevron_right')
};
export const STAGE_ALERT_ICON_SPEC: ToolStepIconSpec = {
  isSymbol: true,
  resource: $r('sys.symbol.exclamationmark_triangle')
};

const TOOL_SNIPPET_PREVIEW_MAX_CHARS: number = 4096;
const MINI_DIFF_MAX_PREVIEW_LINES: number = 16;
const MINI_DIFF_MAX_LINE_CHARS: number = 512;

function collapseSingleLineTraceText(raw: string): string {
  if (raw.indexOf('\n') < 0 && raw.indexOf('\r') < 0 && raw.indexOf('\t') < 0) {
    return raw;
  }
  return raw.replace(/[\r\n\t]+/g, ' ').replace(/ {2,}/g, ' ').trim();
}

class StageToolInteractiveRowModifier implements AttributeModifier<CommonAttribute> {
  private readonly label: ResourceStr;
  private readonly desc: Resource | null;

  constructor(label: ResourceStr, desc: Resource | null) {
    this.label = label;
    this.desc = desc;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(Color.Transparent);
    const text: ResourceStr = this.label;
    if (typeof text === 'string') {
      instance.accessibilityText(text);
    } else {
      instance.accessibilityText(text);
    }
    if (this.desc !== null) {
      instance.accessibilityDescription(this.desc);
    } else {
      instance.accessibilityDescription('');
    }
  }

  applyPressedAttribute(instance: CommonAttribute): void {
    instance.backgroundColor(ORBIT_COLOR.headerBtnPressed);
  }
}

function truncateDisplayText(text: string, maxChars: number): string {
  if (text.length <= maxChars) {
    return text;
  }
  let end: number = maxChars;
  const lastCode: number = text.charCodeAt(end - 1);
  if (lastCode >= 0xD800 && lastCode <= 0xDBFF && end > 1) {
    end -= 1;
  }
  return `${text.slice(0, end)}…`;
}

// Cached chrome-capped (1.45x) monospace text modifiers matching sibling orbitTextMeta chrome scale.
const TOOL_MONO_PRIMARY_CHROME_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgPrimary,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const TOOL_MONO_SECONDARY_CHROME_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgSecondary,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const TOOL_MONO_MUTED_CHROME_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.fgMuted,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const TOOL_MONO_DIRECT_CHROME_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDirect,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const TOOL_MONO_DANGER_CHROME_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDanger,
  FontWeight.Medium,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);
const TOOL_MONO_DANGER_NORMAL_CHROME_MOD: OrbitTextModifier = new OrbitTextModifier(
  OrbitTokens.FONT_META,
  ORBIT_COLOR.statusDanger,
  FontWeight.Normal,
  true,
  OrbitTokens.MAX_FONT_SCALE_CHROME
);

// Expands 32vp (`CONTROL_PILL_MD`) capsule pills vertically to >=40vp (`HIT_COMPACT`) while
// preserving full 100% bounds when text wraps taller at 1.45x chrome font scale.
const CAPSULE_PILL_HIT_REGIONS: Array<Rectangle> = [
  { x: 0, y: 0, width: '100%', height: '100%' },
  { x: 0, y: -OrbitTokens.SPACE_XS, width: '100%', height: OrbitTokens.HIT_COMPACT }
];

// Matches turn-level stall action pill (`StageRowViews.ets`: 36vp `CONTROL_SM` -> >=40vp).
const STALL_ACTION_HIT_REGIONS: Array<Rectangle> = [
  { x: 0, y: 0, width: '100%', height: '100%' },
  { x: 0, y: -2, width: '100%', height: OrbitTokens.HIT_COMPACT }
];

function isFilePathStepKind(kind: string): boolean {
  return (
    kind === 'file_read' ||
    kind === 'read' ||
    kind === 'file_edit' ||
    kind === 'edit' ||
    kind === 'file_create' ||
    kind === 'create' ||
    kind === 'write'
  );
}

function isFileDiffStepKind(kind: string): boolean {
  return (
    kind === 'edit' ||
    kind === 'create' ||
    kind === 'file_edit' ||
    kind === 'file_create' ||
    kind === 'write'
  );
}

function iconSpecFromRustKind(iconKind: string): ToolStepIconSpec | null {
  if (iconKind === 'shell') {
    return ICON_SPEC_SHELL;
  }
  if (iconKind === 'file_create') {
    return ICON_SPEC_FILE_CREATE;
  }
  if (iconKind === 'file_edit') {
    return ICON_SPEC_FILE_EDIT;
  }
  if (iconKind === 'file_read') {
    return ICON_SPEC_FILE_READ;
  }
  if (iconKind === 'web') {
    return ICON_SPEC_WEB;
  }
  if (iconKind === 'search_files') {
    return ICON_SPEC_SEARCH_FILES;
  }
  if (iconKind === 'search_text') {
    return ICON_SPEC_SEARCH_TEXT;
  }
  if (iconKind === 'subagent') {
    return ICON_SPEC_SUBAGENT;
  }
  if (iconKind === 'timer') {
    return ICON_SPEC_TIMER;
  }
  if (iconKind === 'message') {
    return ICON_SPEC_MESSAGE;
  }
  if (iconKind === 'plan') {
    return ICON_SPEC_PLAN;
  }
  if (iconKind === 'mcp') {
    return ICON_SPEC_MCP;
  }
  if (iconKind === 'generic') {
    return ICON_SPEC_GENERIC;
  }
  return null;
}

export function resolveToolStepIconSpec(
  desc: ToolStepDescriptorDto | null,
  toolName: string = ''
): ToolStepIconSpec {
  if (desc !== null && desc.icon_kind !== undefined && desc.icon_kind.length > 0) {
    const resolved: ToolStepIconSpec | null = iconSpecFromRustKind(desc.icon_kind);
    if (resolved !== null) {
      return resolved;
    }
  }
  const lowerTool: string = toolName.trim().toLowerCase();
  const lowerVerb: string = desc !== null ? desc.verb.trim().toLowerCase() : '';
  if (desc !== null) {
    if (desc.kind === 'shell') {
      return ICON_SPEC_SHELL;
    }
    if (desc.kind === 'file_create' || desc.kind === 'create' || desc.kind === 'write') {
      return ICON_SPEC_FILE_CREATE;
    }
    if (desc.kind === 'file_edit' || desc.kind === 'edit') {
      return ICON_SPEC_FILE_EDIT;
    }
    if (desc.kind === 'file_read' || desc.kind === 'read') {
      return ICON_SPEC_FILE_READ;
    }
    if (desc.kind === 'search') {
      if (
        lowerTool.includes('web') ||
        lowerTool.includes('fetch') ||
        lowerTool.includes('url') ||
        lowerVerb.includes('web') ||
        lowerVerb.includes('fetch')
      ) {
        return ICON_SPEC_WEB;
      }
      if (lowerTool.includes('glob') || lowerTool.includes('find_by_name') || lowerVerb.includes('find file')) {
        return ICON_SPEC_SEARCH_FILES;
      }
      return ICON_SPEC_SEARCH_TEXT;
    }
    if (desc.kind === 'subagent') {
      return ICON_SPEC_SUBAGENT;
    }
    if (desc.kind === 'timer') {
      return ICON_SPEC_TIMER;
    }
  }
  if (lowerTool.includes('timer') || lowerTool.includes('schedule')) {
    return ICON_SPEC_TIMER;
  }
  if (
    lowerTool.includes('send_message') ||
    lowerTool.includes('message_peer') ||
    lowerTool.includes('send_agent_prompt')
  ) {
    return ICON_SPEC_MESSAGE;
  }
  if (
    lowerTool.includes('todo') ||
    lowerTool.includes('plan') ||
    lowerTool.includes('update_steps') ||
    lowerVerb.includes('plan') ||
    lowerVerb.includes('todo')
  ) {
    return ICON_SPEC_PLAN;
  }
  if (lowerTool.startsWith('mcp_') || lowerTool.includes('mcp')) {
    return ICON_SPEC_MCP;
  }
  if (lowerTool.includes('web') || lowerTool.includes('fetch')) {
    return ICON_SPEC_WEB;
  }
  return ICON_SPEC_GENERIC;
}

export function resolveToolStepSymbol(desc: ToolStepDescriptorDto | null, toolName: string = ''): Resource {
  return resolveToolStepIconSpec(desc, toolName).resource;
}

@ComponentV2
export struct StageToolStepGlyph {
  @Param @Require spec: ToolStepIconSpec;
  @Param iconSize: number = 13;
  @Param iconColor: ResourceColor = ORBIT_COLOR.fgMuted;
  @Param slotSize: number = TRACE_ICON_SLOT_VP;
  @Param slotHeight: number = 0;

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.spec.isSymbol) {
        SymbolGlyph(this.spec.resource)
          .fontSize(this.iconSize)
          .minFontScale(1)
          .maxFontScale(1)
          .fontColor([this.iconColor])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      } else {
        OrbitIcon({
          icon: this.spec.resource,
          iconSize: this.iconSize,
          iconColor: this.iconColor
        })
      }
    }
    .width(this.slotSize)
    .height(this.slotHeight > 0 ? this.slotHeight : this.slotSize)
    .flexShrink(0)
    .accessibilityLevel('no')
  }
}

interface MiniDiffPreviewRow {
  key: string;
  isFileHeader: boolean;
  filePath: string;
  line: DiffLineDto | null;
  displayContent: string;
}

@ComponentV2
export struct StageToolRow {
  @Param @Require item: OrbitTimelineItemModel;
  @Param hostId: string = '';
  @Param agentId: string = '';
  @Param cwd: string = '';
  @Param allowInterrupt: boolean = true;
  @Param crewHostId: string = '';
  @Param crewAgentId: string = '';

  @Local private showFullSnippet: boolean = false;
  private readonly store: OrbitHarmonyStore = OrbitHarmonyStore.getInstance();
  private readonly diffHScroller: Scroller = new Scroller();

  private get effectiveHostId(): string {
    return this.hostId.trim().length > 0 ? this.hostId.trim() : this.store.selectedHostId;
  }

  private get effectiveAgentId(): string {
    return this.agentId.trim().length > 0 ? this.agentId.trim() : this.store.selectedAgentId;
  }

  private get effectiveCwd(): string {
    return resolveScopedCwd(this.effectiveHostId, this.cwd, this.store.selectedHostId, this.store.activeCwd);
  }

  private resetTransientViewState(): void {
    this.showFullSnippet = false;
    try {
      this.diffHScroller.scrollTo({ xOffset: 0, yOffset: 0 });
    } catch (_err) {
      // Ignore when horizontal scroller is detached during recycle or non-diff render.
    }
  }

  aboutToReuse(): void {
    this.resetTransientViewState();
  }

  aboutToRecycle(): void {
    this.resetTransientViewState();
  }

  @Monitor('item')
  onItemChanged(_mon: IMonitor): void {
    this.resetTransientViewState();
  }

  @Computed
  get hasExpandableDetail(): boolean {
    const desc = this.item.stepDescriptor;
    const det = this.item.detail;
    if (desc !== null) {
      if (desc.has_expandable_detail) {
        return true;
      }
      if (desc.kind === 'read' || desc.kind === 'file_read') {
        return false;
      }
      return det !== null && (det.output_preview ?? '').trim().length > 0;
    }
    return this.fullStepSnippet.trim().length > 0;
  }

  @Computed
  get effectiveExpanded(): boolean {
    if (!this.hasExpandableDetail) {
      return false;
    }
    const state: number = this.item.userDetailExpandState;
    return state === 1 || (state === 0 && (this.item.detailExpanded || this.item.isTrailingFailure));
  }

  @Computed
  get isSubagentStep(): boolean {
    return this.item.stepDescriptor !== null && this.item.stepDescriptor.kind === 'subagent';
  }

  @Computed
  get hasOpenPathAction(): boolean {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    return desc !== null && desc.open_path !== null && desc.open_path.length > 0;
  }

  @Computed
  get hasReadOpenPathAction(): boolean {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    return (
      desc !== null &&
      (desc.kind === 'read' || desc.kind === 'file_read') &&
      desc.open_path !== null &&
      desc.open_path.length > 0
    );
  }

  @Computed
  get isRowInteractive(): boolean {
    if (this.hasExpandableDetail) {
      return true;
    }
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    if (desc === null) {
      return false;
    }
    if (this.hasReadOpenPathAction) {
      return true;
    }
    if (isFileDiffStepKind(desc.kind) && this.firstDiffFilePath.length > 0) {
      return true;
    }
    if (desc.kind === 'subagent') {
      return true;
    }
    return false;
  }

  @Computed
  get toolIconSpec(): ToolStepIconSpec {
    return resolveToolStepIconSpec(this.item.stepDescriptor, this.item.title);
  }

  @Computed
  get descriptorTargetText(): string {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    if (desc === null || desc.target.length === 0) {
      return '';
    }
    return collapseSingleLineTraceText(desc.target);
  }

  @Computed
  get descriptorSecondaryMeta(): string {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    if (desc === null || desc.secondary_meta === null || desc.secondary_meta.length === 0) {
      return '';
    }
    return collapseSingleLineTraceText(desc.secondary_meta);
  }

  @Computed
  get fallbackTitleText(): string {
    if (this.item.title.length === 0) {
      return '';
    }
    return collapseSingleLineTraceText(this.item.title);
  }

  @Computed
  get descriptorNonZeroExitCode(): number | null {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    if (desc === null || desc.exit_code === null || desc.exit_code === 0) {
      return null;
    }
    return desc.exit_code;
  }

  private openFileTarget(openPath: string): void {
    if (this.hostId.trim().length > 0 || this.cwd.trim().length > 0) {
      this.store.openFileExplorerScoped(this.effectiveHostId, this.effectiveCwd, openPath);
    } else {
      this.store.openFileExplorer(openPath);
    }
    this.store.triggerHapticPreset('selection');
  }

  private openDiffTarget(): void {
    this.store.openTurnChangedFile(
      this.firstDiffFilePath,
      this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
      this.cwd.trim().length > 0 ? this.cwd : undefined
    );
    this.store.triggerHapticPreset('selection');
  }

  private openSubagentTarget(): void {
    const targetCrewHost: string =
      this.crewHostId.trim().length > 0 ? this.crewHostId.trim() : this.effectiveHostId;
    const targetCrewAgent: string =
      this.crewAgentId.trim().length > 0 ? this.crewAgentId.trim() : this.effectiveAgentId;
    const det = this.item.detail;
    const childId: string =
      det !== null && det.child_agent_id !== undefined && det.child_agent_id !== null
        ? det.child_agent_id.trim()
        : '';
    const callId: string = this.item.callId.trim();
    if (childId.length > 0 || callId.length > 0) {
      const entries: SessionSubagentEntryDto[] =
        this.store.getScopedSubagentsForSession(targetCrewHost, targetCrewAgent);
      for (let i = 0; i < entries.length; i++) {
        const sub: SessionSubagentEntryDto = entries[i];
        const subChildId: string = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
        const subProviderId: string =
          sub.provider_subagent_id !== undefined && sub.provider_subagent_id !== null
            ? sub.provider_subagent_id.trim()
            : '';
        if (
          (childId.length > 0 && (subChildId === childId || subProviderId === childId)) ||
          (callId.length > 0 && sub.id.trim() === callId)
        ) {
          this.store.openSubagentEntryInRootScope(
            targetCrewHost,
            targetCrewAgent,
            sub,
            this.effectiveCwd.length > 0 ? this.effectiveCwd : null
          );
          return;
        }
      }
      if (childId.length > 0) {
        const localChildCard: AgentCardDto | null =
          this.store.findAgentCardOnHost(this.effectiveHostId, childId);
        if (localChildCard !== null) {
          this.store.openPeerPanelTab(this.effectiveHostId, localChildCard, this.effectiveHostId);
          return;
        }
        if (targetCrewHost !== this.effectiveHostId) {
          const crewChildCard: AgentCardDto | null =
            this.store.findAgentCardOnHost(targetCrewHost, childId);
          if (crewChildCard !== null) {
            this.store.openPeerPanelTab(targetCrewHost, crewChildCard, this.effectiveHostId);
            return;
          }
        }
      }
    }
    this.store.openSubagentCrewPanel(targetCrewHost, targetCrewAgent);
  }

  private handleRowTap(): void {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    if (!this.hasExpandableDetail) {
      if (desc !== null) {
        if (
          (desc.kind === 'read' || desc.kind === 'file_read') &&
          desc.open_path !== null &&
          desc.open_path.length > 0
        ) {
          this.openFileTarget(desc.open_path);
          return;
        }
        if (isFileDiffStepKind(desc.kind) && this.firstDiffFilePath.length > 0) {
          this.openDiffTarget();
          return;
        }
        if (desc.kind === 'subagent') {
          this.openSubagentTarget();
          return;
        }
      }
      return;
    }
    this.toggleExpanded();
  }

  private toggleExpanded(): void {
    const nextExpanded: boolean = !this.effectiveExpanded;
    // Apply disclosure state directly without UIContext.animateTo:
    // animated ListItem height changes inside List.maintainVisibleContentPosition(true)
    // can cause ArkUI List to jump the scroll viewport backward by multiple screens.
    this.item.userDetailExpandState = nextExpanded ? 1 : -1;
    this.item.detailExpanded = nextExpanded;
    this.store.triggerHapticPreset('selection');
  }

  @Computed
  get totalDiffLineCount(): number {
    const files = this.item.diffFiles;
    let total: number = 0;
    for (let i = 0; i < files.length; i++) {
      total += files[i].lines.length;
    }
    return total;
  }

  @Computed
  get extraDiffLineCount(): number {
    return Math.max(0, this.totalDiffLineCount - MINI_DIFF_MAX_PREVIEW_LINES);
  }

  @Computed
  get miniDiffPreviewRows(): MiniDiffPreviewRow[] {
    const files = this.item.diffFiles;
    const rows: MiniDiffPreviewRow[] = [];
    const multiFile: boolean = files.length > 1;
    let diffLineCount: number = 0;
    for (let fIdx = 0; fIdx < files.length && diffLineCount < MINI_DIFF_MAX_PREVIEW_LINES; fIdx++) {
      const df = files[fIdx];
      if (multiFile) {
        rows.push({
          key: `fh_${df.path}_${fIdx}`,
          isFileHeader: true,
          filePath: df.path,
          line: null,
          displayContent: ''
        });
      }
      for (let lIdx = 0; lIdx < df.lines.length && diffLineCount < MINI_DIFF_MAX_PREVIEW_LINES; lIdx++) {
        const line: DiffLineDto = df.lines[lIdx];
        rows.push({
          key: `dl_${df.path}_${fIdx}_${lIdx}`,
          isFileHeader: false,
          filePath: df.path,
          line: line,
          displayContent: truncateDisplayText(line.content, MINI_DIFF_MAX_LINE_CHARS)
        });
        diffLineCount++;
      }
    }
    return rows;
  }

  @Computed
  get firstDiffFilePath(): string {
    if (this.item.diffFiles.length > 0) {
      return this.item.diffFiles[0].path;
    }
    if (this.item.detail !== null && (this.item.detail.path ?? '').length > 0) {
      return this.item.detail.path ?? '';
    }
    return '';
  }

  @Computed
  get fullStepSnippet(): string {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    const det = this.item.detail;
    const parts: string[] = [];
    if (det !== null) {
      if ((det.command ?? '').trim().length > 0) {
        parts.push(`$ ${(det.command ?? '').trim()}`);
      }
      if (det.cwd !== undefined && det.cwd !== null && det.cwd.trim().length > 0) {
        parts.push(`cwd: ${det.cwd.trim()}`);
      }
      if ((det.path ?? '').trim().length > 0) {
        let pathLine = (det.path ?? '').trim();
        if (det.start_line !== undefined && det.start_line !== null) {
          pathLine = det.end_line !== undefined && det.end_line !== null
            ? `${pathLine}:${det.start_line}-${det.end_line}`
            : `${pathLine}:${det.start_line}`;
        }
        parts.push(pathLine);
      }
      if ((det.query ?? '').trim().length > 0) {
        parts.push(`query: ${(det.query ?? '').trim()}`);
      }
      if (det.scope !== undefined && det.scope !== null && det.scope.trim().length > 0) {
        parts.push(`scope: ${det.scope.trim()}`);
      }
      if ((det.role ?? '').trim().length > 0) {
        parts.push(`subagent: ${(det.role ?? '').trim()}`);
      }
      if ((det.tool_name ?? '').trim().length > 0 && parts.length === 0) {
        parts.push(`tool: ${(det.tool_name ?? '').trim()}`);
      }
      if ((det.prompt_preview ?? '').trim().length > 0) {
        parts.push((det.prompt_preview ?? '').trim());
      }
      if (
        det.output_preview !== undefined &&
        det.output_preview !== null &&
        det.output_preview.trim().length > 0
      ) {
        parts.push(det.output_preview.trim());
      } else if (
        det.unified_diff !== undefined &&
        det.unified_diff !== null &&
        det.unified_diff.trim().length > 0
      ) {
        parts.push(det.unified_diff.trim());
      } else if ((det.arguments_json ?? '').trim().length > 0) {
        parts.push((det.arguments_json ?? '').trim());
      }
      if (det.exit_code !== undefined && det.exit_code !== null && det.exit_code !== 0) {
        parts.push(`exit code: ${det.exit_code}`);
      }
    }
    if (parts.length === 0) {
      if (desc !== null) {
        const header = desc.target.length > 0 ? `${desc.verb} ${desc.target}` : desc.verb;
        if (desc.secondary_meta !== null && desc.secondary_meta.length > 0) {
          return `${header}\n${desc.secondary_meta}`;
        }
        return header;
      }
      return (this.item.title.length > 0 ? this.item.title : (this.item.rawText || 'Tool call completed')).trim();
    }
    return parts.join('\n');
  }

  @Computed
  get isSnippetTruncated(): boolean {
    return this.fullStepSnippet.length > TOOL_SNIPPET_PREVIEW_MAX_CHARS;
  }

  @Computed
  get displaySnippet(): string {
    if (this.showFullSnippet || !this.isSnippetTruncated) {
      return this.fullStepSnippet;
    }
    return truncateDisplayText(this.fullStepSnippet, TOOL_SNIPPET_PREVIEW_MAX_CHARS);
  }

  @Computed
  get liveStepElapsedLabel(): string {
    const desc = this.item.stepDescriptor;
    const isRunning = desc !== null ? desc.is_running : this.item.status === 'running';
    if (!isRunning || this.item.startedAtMs <= 0) {
      return '';
    }
    const elapsedSec = Math.max(0, this.store.liveClockSec - Math.floor(this.item.startedAtMs / 1000));
    return elapsedSec > 0 ? formatElapsedDurationSec(elapsedSec) : '';
  }

  @Computed
  get descriptorInteractiveRowModifier(): StageToolInteractiveRowModifier {
    const desc: ToolStepDescriptorDto | null = this.item.stepDescriptor;
    let label: ResourceStr =
      this.item.title.length > 0 ? this.item.title : $r('app.string.timeline_type_tool');
    if (desc !== null) {
      const parts: string[] = [];
      if (desc.verb.trim().length > 0) {
        parts.push(desc.verb.trim());
      }
      if (desc.target.trim().length > 0) {
        parts.push(desc.target.trim());
      }
      if (this.descriptorSecondaryMeta.trim().length > 0) {
        parts.push(this.descriptorSecondaryMeta.trim());
      }
      if (this.liveStepElapsedLabel.length > 0) {
        parts.push(this.liveStepElapsedLabel);
      } else if (desc.additions > 0 || desc.deletions > 0) {
        if (desc.additions > 0) {
          parts.push(`+${desc.additions}`);
        }
        if (desc.deletions > 0) {
          parts.push(`-${desc.deletions}`);
        }
      }
      const joined: string = parts.join(' ').trim();
      if (joined.length > 0) {
        label = joined;
      }
    }
    let actionDesc: Resource | null = null;
    if (!this.hasExpandableDetail && desc !== null) {
      if (desc.kind === 'subagent') {
        actionDesc = $r('app.string.stage_open_subagent');
      } else if (isFileDiffStepKind(desc.kind) && this.firstDiffFilePath.length > 0) {
        actionDesc = $r('app.string.stage_review_changes');
      } else if (this.hasReadOpenPathAction) {
        actionDesc = $r('app.string.action_open');
      }
    } else {
      const exitCode: number | null = this.descriptorNonZeroExitCode;
      if (exitCode !== null) {
        actionDesc = $r('app.string.automations_exit_code', exitCode);
      }
    }
    return new StageToolInteractiveRowModifier(label, actionDesc);
  }

  @Computed
  get fallbackInteractiveRowModifier(): StageToolInteractiveRowModifier {
    const label: ResourceStr =
      this.item.title.length > 0
        ? (this.liveStepElapsedLabel.length > 0
            ? `${this.item.title} ${this.liveStepElapsedLabel}`
            : this.item.title)
        : $r('app.string.timeline_type_tool');
    return new StageToolInteractiveRowModifier(label, null);
  }

  @Builder
  private renderDescriptorRowContent() {
    if (this.item.stepDescriptor !== null) {
      if (
        this.item.isTrailingFailure ||
        this.item.stepDescriptor.is_failed ||
        this.item.stepDescriptor.is_denied
      ) {
        StageToolStepGlyph({
          spec: STAGE_ALERT_ICON_SPEC,
          iconSize: 13,
          iconColor: ORBIT_COLOR.statusDanger,
          slotSize: TRACE_ICON_SLOT_VP
        })
      } else {
        StageToolStepGlyph({
          spec: this.toolIconSpec,
          iconSize: 13,
          iconColor: this.item.stepDescriptor.is_running
            ? ORBIT_COLOR.fgSecondary
            : ORBIT_COLOR.fgMuted,
          slotSize: TRACE_ICON_SLOT_VP
        })
      }

      Row({ space: OrbitTokens.SPACE_XS }) {
        Text(this.item.stepDescriptor.verb)
          .attributeModifier(
            orbitTextMeta(
              this.item.stepDescriptor.is_failed || this.item.stepDescriptor.is_denied
                ? ORBIT_COLOR.statusDanger
                : ORBIT_COLOR.fgSecondary,
              FontWeight.Medium
            )
          )
          .maxLines(1)
          .wordBreak(WordBreak.BREAK_ALL)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize(
            this.descriptorTargetText.length > 0 ? { maxWidth: '42%' } : {}
          )
          .flexShrink(this.descriptorTargetText.length > 0 ? 0 : 1)

        if (this.descriptorTargetText.length > 0) {
          Text(this.descriptorTargetText)
            .attributeModifier(
              this.item.stepDescriptor.is_failed || this.item.stepDescriptor.is_denied
                ? TOOL_MONO_DANGER_CHROME_MOD
                : TOOL_MONO_PRIMARY_CHROME_MOD
            )
            .maxLines(1)
            .wordBreak(WordBreak.BREAK_ALL)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .ellipsisMode(
              isFilePathStepKind(this.item.stepDescriptor.kind)
                ? EllipsisMode.CENTER
                : EllipsisMode.END
            )
            .flexShrink(1)
        }

        if (this.descriptorSecondaryMeta.length > 0) {
          Text(this.descriptorSecondaryMeta)
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .wordBreak(WordBreak.BREAK_ALL)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize(
              this.descriptorTargetText.length > 0 ? { maxWidth: '35%' } : {}
            )
            .flexShrink(this.descriptorSecondaryMeta.length <= 16 ? 0 : 1)
        }
      }
      .alignItems(VerticalAlign.Center)
      .layoutWeight(1)

      if (this.liveStepElapsedLabel.length > 0) {
        Text(this.liveStepElapsedLabel)
          .attributeModifier(TOOL_MONO_MUTED_CHROME_MOD)
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .flexShrink(0)
      } else if (
        this.item.stepDescriptor.additions > 0 ||
        this.item.stepDescriptor.deletions > 0
      ) {
        Row({ space: OrbitTokens.SPACE_XS }) {
          if (this.item.stepDescriptor.additions > 0) {
            Text(`+${this.item.stepDescriptor.additions}`)
              .attributeModifier(TOOL_MONO_DIRECT_CHROME_MOD)
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .flexShrink(0)
          }
          if (this.item.stepDescriptor.deletions > 0) {
            Text(`-${this.item.stepDescriptor.deletions}`)
              .attributeModifier(TOOL_MONO_DANGER_CHROME_MOD)
              .fontFeature('"tnum" 1')
              .maxLines(1)
              .flexShrink(0)
          }
        }
        .alignItems(VerticalAlign.Center)
        .flexShrink(0)
      } else if (this.descriptorNonZeroExitCode !== null) {
        Text($r('app.string.automations_exit_code', this.descriptorNonZeroExitCode ?? 0))
          .attributeModifier(TOOL_MONO_DANGER_CHROME_MOD)
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .flexShrink(0)
      }

      if (this.hasExpandableDetail) {
        OrbitDisclosureChevron({
          expanded: this.effectiveExpanded,
          iconSize: 12,
          slotSize: TRACE_ICON_SLOT_VP,
          iconColor: ORBIT_COLOR.fgMuted
        })
          .accessibilityLevel('no')
      } else if (this.hasReadOpenPathAction) {
        StageToolStepGlyph({
          spec: ICON_SPEC_FILE_LINK,
          iconSize: 12,
          iconColor: ORBIT_COLOR.fgMuted,
          slotSize: TRACE_ICON_SLOT_VP
        })
      } else if (this.isRowInteractive) {
        StageToolStepGlyph({
          spec: ICON_SPEC_LINK_CHEVRON,
          iconSize: 12,
          iconColor: ORBIT_COLOR.fgMuted,
          slotSize: TRACE_ICON_SLOT_VP
        })
      }
    }
  }

  @Builder
  private renderFallbackRowContent() {
    if (this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied') {
      StageToolStepGlyph({
        spec: STAGE_ALERT_ICON_SPEC,
        iconSize: 13,
        iconColor: ORBIT_COLOR.statusDanger,
        slotSize: TRACE_ICON_SLOT_VP
      })
    } else {
      StageToolStepGlyph({
        spec: this.toolIconSpec,
        iconSize: 13,
        iconColor: ORBIT_COLOR.fgMuted,
        slotSize: TRACE_ICON_SLOT_VP
      })
    }
    Text(this.fallbackTitleText.length > 0 ? this.fallbackTitleText : $r('app.string.timeline_type_tool'))
      .attributeModifier(
        this.item.status === 'failed' || this.item.status === 'denied'
          ? TOOL_MONO_DANGER_NORMAL_CHROME_MOD
          : TOOL_MONO_SECONDARY_CHROME_MOD
      )
      .maxLines(1)
      .wordBreak(WordBreak.BREAK_ALL)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .layoutWeight(1)
    if (this.liveStepElapsedLabel.length > 0) {
      Text(this.liveStepElapsedLabel)
        .attributeModifier(TOOL_MONO_MUTED_CHROME_MOD)
        .fontFeature('"tnum" 1')
        .maxLines(1)
        .flexShrink(0)
    }
    if (this.hasExpandableDetail) {
      OrbitDisclosureChevron({
        expanded: this.effectiveExpanded,
        iconSize: 12,
        slotSize: TRACE_ICON_SLOT_VP,
        iconColor: ORBIT_COLOR.fgMuted
      })
        .accessibilityLevel('no')
    }
  }

  @Builder
  private renderDescriptorRow() {
    if (this.item.stepDescriptor !== null) {
      if (this.isRowInteractive) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderDescriptorRowContent()
        }
        .width('100%')
        .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
        .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .attributeModifier(this.descriptorInteractiveRowModifier)
        .hoverEffect(HoverEffect.Highlight)
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityStateDescription(
          this.hasExpandableDetail
            ? (this.effectiveExpanded
                ? $r('app.string.a11y_state_expanded')
                : $r('app.string.a11y_state_collapsed'))
            : undefined
        )
        .onClick((): void => {
          this.handleRowTap();
        })
      } else {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderDescriptorRowContent()
        }
        .width('100%')
        .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
        .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.None)
        .hitTestBehavior(HitTestMode.None)
        .alignItems(VerticalAlign.Center)
      }
    } else {
      if (this.isRowInteractive) {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderFallbackRowContent()
        }
        .width('100%')
        .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
        .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .attributeModifier(this.fallbackInteractiveRowModifier)
        .hoverEffect(HoverEffect.Highlight)
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .accessibilityStateDescription(
          this.effectiveExpanded
            ? $r('app.string.a11y_state_expanded')
            : $r('app.string.a11y_state_collapsed')
        )
        .onClick((): void => {
          this.handleRowTap();
        })
      } else {
        Row({ space: OrbitTokens.SPACE_SM }) {
          this.renderFallbackRowContent()
        }
        .width('100%')
        .constraintSize({ minHeight: TRACE_CHILD_ROW_MIN_HEIGHT_VP })
        .padding({ top: OrbitTokens.SPACE_MICRO, bottom: OrbitTokens.SPACE_MICRO })
        .borderRadius(OrbitTokens.RADIUS_SM)
        .backgroundColor(Color.Transparent)
        .hoverEffect(HoverEffect.None)
        .hitTestBehavior(HitTestMode.None)
        .alignItems(VerticalAlign.Center)
      }
    }
  }

  @Builder
  private renderOpenSubagentButton() {
    Button($r('app.string.stage_open_subagent'), { type: ButtonType.Capsule, stateEffect: true })
      .attributeModifier(
        orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
      )
      .constraintSize({
        minWidth: OrbitTokens.HIT_COMPACT,
        minHeight: OrbitTokens.CONTROL_PILL_MD
      })
      .padding({
        left: OrbitTokens.SPACE_MD,
        right: OrbitTokens.SPACE_MD,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
      .responseRegion(CAPSULE_PILL_HIT_REGIONS)
      .onClick((): void => {
        this.openSubagentTarget();
      })
  }

  @Builder
  private renderSnippetTruncationBar() {
    if (this.isSnippetTruncated) {
      Row({ space: OrbitTokens.SPACE_SM }) {
        if (!this.showFullSnippet) {
          Text($r('app.string.stage_output_truncated_hint', this.fullStepSnippet.length))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        } else {
          Blank()
        }
        Button(
          this.showFullSnippet
            ? $r('app.string.stage_collapse_output')
            : $r('app.string.stage_show_full_output'),
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .attributeModifier(
            orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
          )
          .constraintSize({
            minWidth: OrbitTokens.HIT_COMPACT,
            minHeight: OrbitTokens.CONTROL_PILL_MD
          })
          .padding({
            left: OrbitTokens.SPACE_MD,
            right: OrbitTokens.SPACE_MD,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
          .responseRegion(CAPSULE_PILL_HIT_REGIONS)
          .onClick((): void => {
            this.showFullSnippet = !this.showFullSnippet;
            this.store.triggerHapticPreset('selection');
          })
      }
      .width('100%')
      .padding({
        left: OrbitTokens.SPACE_SM,
        right: OrbitTokens.SPACE_SM,
        top: OrbitTokens.SPACE_XS,
        bottom: OrbitTokens.SPACE_XS
      })
      .border({
        width: { top: OrbitTokens.HAIRLINE },
        color: ORBIT_COLOR.hairline
      })
      .alignItems(VerticalAlign.Center)
    }
  }

  @Builder
  private renderExpandedToolDetail() {
    if (this.item.diffFiles.length > 0) {
      // Scrollbar flush-edge invariant: keep outer bordered box unpadded and place padding
      // inside `Scroll()` content so scrollbars always render flush against the box edge.
      Column({ space: 0 }) {
        Scroll(this.diffHScroller) {
          Column({ space: 2 }) {
            ForEach(
              this.miniDiffPreviewRows,
              (row: MiniDiffPreviewRow) => {
                if (row.isFileHeader) {
                  Text(stripWorkspacePrefix(row.filePath, this.effectiveCwd))
                    .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary, FontWeight.Bold))
                    .padding({
                      left: OrbitTokens.SPACE_SM,
                      right: OrbitTokens.SPACE_SM,
                      top: OrbitTokens.SPACE_XS,
                      bottom: 2
                    })
                    .maxLines(1)
                } else if (row.line !== null) {
                  if (row.line.kind === 'hunk_header' || row.line.kind === 'meta') {
                    Text(row.displayContent)
                      .attributeModifier(orbitTextMono(ORBIT_COLOR.fgSecondary))
                      .constraintSize({ minWidth: '100%' })
                      .copyOption(CopyOptions.LocalDevice)
                      .backgroundColor(Color.Transparent)
                      .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                      .maxLines(1)
                  } else {
                    Text() {
                      Span(
                        row.line.kind === 'added'
                          ? '+ '
                          : (row.line.kind === 'removed' ? '- ' : '  ')
                      )
                        .font(orbitSpanMonoFont(FontWeight.Medium))
                        .fontColor(
                          row.line.kind === 'added'
                            ? ORBIT_COLOR.statusDirect
                            : (row.line.kind === 'removed' ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.fgMuted)
                        )
                      Span(row.displayContent)
                        .font(orbitSpanMonoFont(FontWeight.Normal))
                        .fontColor(ORBIT_COLOR.fgPrimary)
                    }
                    .fontSize(OrbitTokens.FONT_META)
                    .maxFontScale(OrbitTokens.MAX_FONT_SCALE_BODY)
                    .constraintSize({ minWidth: '100%' })
                    .copyOption(CopyOptions.LocalDevice)
                    .backgroundColor(
                      row.line.kind === 'added'
                        ? ORBIT_COLOR.diffAddedBg
                        : (row.line.kind === 'removed' ? ORBIT_COLOR.diffRemovedBg : Color.Transparent)
                    )
                    .padding({ left: OrbitTokens.SPACE_SM, right: OrbitTokens.SPACE_SM })
                    .maxLines(1)
                  }
                }
              },
              (row: MiniDiffPreviewRow): string => row.key
            )
          }
          .padding({ top: OrbitTokens.SPACE_SM, bottom: OrbitTokens.SPACE_SM })
          .constraintSize({ minWidth: '100%' })
          .alignItems(HorizontalAlign.Start)
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .onTouch((event: TouchEvent): void => {
          handleOrbitHorizontalScrollTouch(event, this.diffHScroller);
        })
        .onWillScroll(
          (xOffset: number, _yOffset: number, scrollState: ScrollState, scrollSource: ScrollSource): OffsetResult | void => {
            return handleOrbitHorizontalWillScroll(xOffset, scrollState, scrollSource, this.diffHScroller);
          }
        )
        .onDidScroll((xOffset: number, _yOffset: number, scrollState: ScrollState): void => {
          handleOrbitHorizontalDidScroll(xOffset, scrollState);
        })
        .width('100%')

        if (this.extraDiffLineCount > 0) {
          Text($r('app.string.stage_diff_more_lines', this.extraDiffLineCount))
            .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgMuted))
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
            .padding({
              left: OrbitTokens.SPACE_SM,
              right: OrbitTokens.SPACE_SM,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .border({
              width: { top: OrbitTokens.HAIRLINE },
              color: ORBIT_COLOR.hairline
            })
        }

        Row({ space: OrbitTokens.SPACE_SM }) {
          if (this.hasOpenPathAction) {
            Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
              )
              .constraintSize({
                minWidth: OrbitTokens.HIT_COMPACT,
                minHeight: OrbitTokens.CONTROL_PILL_MD
              })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
              .responseRegion(CAPSULE_PILL_HIT_REGIONS)
              .onClick((): void => {
                const openPath: string | null = this.item.stepDescriptor?.open_path ?? null;
                if (openPath !== null) {
                  this.openFileTarget(openPath);
                }
              })
          }
          if (this.isSubagentStep) {
            this.renderOpenSubagentButton()
          }
          OrbitCopyIconButton({
            content: this.fullStepSnippet,
            toastLabel: $r('app.string.toast_copied_clipboard'),
            accessibilityLabel: $r('app.string.action_copy'),
            buttonSize: OrbitTokens.CONTROL_PILL_MD,
            minHitSize: OrbitTokens.HIT_COMPACT,
            iconSize: 13
          })
          Button($r('app.string.sidebar_fullDiff'), { type: ButtonType.Capsule, stateEffect: true })
            .attributeModifier(
              orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.subtleSurface)
            )
            .constraintSize({
              minWidth: OrbitTokens.HIT_COMPACT,
              minHeight: OrbitTokens.CONTROL_PILL_MD
            })
            .padding({
              left: OrbitTokens.SPACE_MD,
              right: OrbitTokens.SPACE_MD,
              top: OrbitTokens.SPACE_XS,
              bottom: OrbitTokens.SPACE_XS
            })
            .responseRegion(CAPSULE_PILL_HIT_REGIONS)
            .onClick((): void => {
              this.openDiffTarget();
            })
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_SM,
          right: OrbitTokens.SPACE_SM,
          top: OrbitTokens.SPACE_XS,
          bottom: OrbitTokens.SPACE_XS
        })
        .border({
          width: { top: OrbitTokens.HAIRLINE },
          color: ORBIT_COLOR.hairline
        })
        .alignItems(VerticalAlign.Center)
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .backgroundColor(ORBIT_COLOR.code)
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({
        width: OrbitTokens.HAIRLINE,
        color: this.item.isTrailingFailure ? ORBIT_COLOR.statusDanger : ORBIT_COLOR.hairline
      })
      .clip(true)
    } else {
      Column({ space: 0 }) {
        if (this.hasOpenPathAction || this.isSubagentStep) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            if (this.hasOpenPathAction) {
              Button($r('app.string.action_open'), { type: ButtonType.Capsule, stateEffect: true })
                .attributeModifier(
                  orbitButtonMeta(ORBIT_COLOR.fgSecondary, ORBIT_COLOR.subtleSurface)
                )
                .constraintSize({
                  minWidth: OrbitTokens.HIT_COMPACT,
                  minHeight: OrbitTokens.CONTROL_PILL_MD
                })
                .padding({
                  left: OrbitTokens.SPACE_MD,
                  right: OrbitTokens.SPACE_MD,
                  top: OrbitTokens.SPACE_XS,
                  bottom: OrbitTokens.SPACE_XS
                })
                .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
                .responseRegion(CAPSULE_PILL_HIT_REGIONS)
                .onClick((): void => {
                  const openPath: string | null = this.item.stepDescriptor?.open_path ?? null;
                  if (openPath !== null) {
                    this.openFileTarget(openPath);
                  }
                })
            }
            if (this.isSubagentStep) {
              this.renderOpenSubagentButton()
            }
            Blank()
            OrbitCopyIconButton({
              content: this.fullStepSnippet,
              toastLabel: $r('app.string.toast_copied_clipboard'),
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.CONTROL_PILL_MD,
              minHitSize: OrbitTokens.HIT_COMPACT,
              iconSize: 13
            })
          }
          .width('100%')
          .padding({
            left: OrbitTokens.SPACE_SM,
            right: OrbitTokens.SPACE_SM,
            top: OrbitTokens.SPACE_XS,
            bottom: OrbitTokens.SPACE_XS
          })
          .border({
            width: { bottom: OrbitTokens.HAIRLINE },
            color: ORBIT_COLOR.hairline
          })
          .alignItems(VerticalAlign.Center)

          Scroll() {
            Text(this.displaySnippet)
              .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
              .wordBreak(WordBreak.BREAK_WORD)
              .width('100%')
              .padding(OrbitTokens.SPACE_SM)
              .copyOption(CopyOptions.LocalDevice)
          }
          .scrollable(ScrollDirection.Vertical)
          .scrollBar(BarState.Auto)
          .constraintSize({ maxHeight: 220 })
          .nestedScroll({
            scrollForward: NestedScrollMode.SELF_FIRST,
            scrollBackward: NestedScrollMode.SELF_FIRST
          })
          .width('100%')

          this.renderSnippetTruncationBar()
        } else {
          Stack({ alignContent: Alignment.TopEnd }) {
            Scroll() {
              Text(this.displaySnippet)
                .attributeModifier(orbitTextMono(ORBIT_COLOR.fgPrimary))
                .lineHeight(OrbitTokens.LINE_HEIGHT_META)
                .wordBreak(WordBreak.BREAK_WORD)
                .width('100%')
                .padding({
                  left: OrbitTokens.SPACE_SM,
                  top: OrbitTokens.SPACE_SM,
                  bottom: OrbitTokens.SPACE_SM,
                  right: OrbitTokens.CONTROL_PILL_MD + OrbitTokens.SPACE_LG
                })
                .copyOption(CopyOptions.LocalDevice)
            }
            .scrollable(ScrollDirection.Vertical)
            .scrollBar(BarState.Auto)
            .constraintSize({ maxHeight: 220 })
            .nestedScroll({
              scrollForward: NestedScrollMode.SELF_FIRST,
              scrollBackward: NestedScrollMode.SELF_FIRST
            })
            .width('100%')

            OrbitCopyIconButton({
              content: this.fullStepSnippet,
              toastLabel: $r('app.string.toast_copied_clipboard'),
              accessibilityLabel: $r('app.string.action_copy'),
              buttonSize: OrbitTokens.CONTROL_PILL_MD,
              minHitSize: OrbitTokens.HIT_COMPACT,
              iconSize: 13
            })
              .margin({ top: OrbitTokens.SPACE_XS, right: OrbitTokens.SPACE_SM })
          }
          .width('100%')
          .constraintSize({ minHeight: OrbitTokens.HIT_COMPACT })

          this.renderSnippetTruncationBar()
        }
      }
      .width('100%')
      .backgroundColor(
        this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied'
          ? ORBIT_COLOR.statusDangerSoft
          : ORBIT_COLOR.code
      )
      .borderRadius(OrbitTokens.RADIUS_SM)
      .border({
        width: OrbitTokens.HAIRLINE,
        color:
          this.item.isTrailingFailure || this.item.status === 'failed' || this.item.status === 'denied'
            ? ORBIT_COLOR.statusDanger
            : ORBIT_COLOR.hairline
      })
      .clip(true)
    }
  }

  build() {
    Column({ space: 0 }) {
      this.renderDescriptorRow()

      if (this.effectiveExpanded) {
        Column() {
          this.renderExpandedToolDetail()
        }
        .width('100%')
        .margin({ bottom: OrbitTokens.SPACE_XS })
        .alignItems(HorizontalAlign.Start)
      }

      if (this.item.showStallBanner) {
        Column({ space: OrbitTokens.SPACE_SM }) {
          Row({ space: OrbitTokens.SPACE_SM }) {
            StageToolStepGlyph({
              spec: STAGE_ALERT_ICON_SPEC,
              iconSize: 13,
              iconColor: ORBIT_COLOR.statusWarning,
              slotSize: TRACE_ICON_SLOT_VP,
              slotHeight: OrbitTokens.LINE_HEIGHT_META
            })
            Text($r('app.string.stage_stalled_hint'))
              .attributeModifier(orbitTextMeta(ORBIT_COLOR.fgSecondary))
              .lineHeight(OrbitTokens.LINE_HEIGHT_META)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)

          if (this.allowInterrupt) {
            Button($r('app.string.stage_interrupt_and_continue'), { type: ButtonType.Capsule, stateEffect: true })
              .attributeModifier(
                orbitButtonMeta(ORBIT_COLOR.fgPrimary, ORBIT_COLOR.listCard)
              )
              .constraintSize({ minHeight: OrbitTokens.CONTROL_SM })
              .padding({
                left: OrbitTokens.SPACE_MD,
                right: OrbitTokens.SPACE_MD,
                top: OrbitTokens.SPACE_XS,
                bottom: OrbitTokens.SPACE_XS
              })
              .responseRegion(STALL_ACTION_HIT_REGIONS)
              .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.borderDefault })
              .hoverEffect(HoverEffect.Highlight)
              .onClick((): void => {
                this.store.triggerHapticPreset('selection');
                this.store.interruptAndContinueCurrentAgent(
                  this.hostId.trim().length > 0 ? this.hostId.trim() : undefined,
                  this.agentId.trim().length > 0 ? this.agentId.trim() : undefined
                );
              })
          }
        }
        .width('100%')
        .padding({
          left: OrbitTokens.SPACE_MD,
          right: OrbitTokens.SPACE_MD,
          top: OrbitTokens.SPACE_SM,
          bottom: OrbitTokens.SPACE_SM
        })
        .backgroundColor(ORBIT_COLOR.statusWarningSoft)
        .borderRadius(OrbitTokens.RADIUS_SM)
        .border({ width: OrbitTokens.HAIRLINE, color: ORBIT_COLOR.hairline })
        .margin({ bottom: OrbitTokens.SPACE_XS })
        .alignItems(HorizontalAlign.Start)
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .clip(true)
  }
}
