import { Suspense, lazy, useRef, useState } from "react";
import { useSettingsWorkspaces } from "./settings-workspaces";
import { Folder } from "lucide-react";
import type { InstructionsGuard } from "./instructions-section";
import { SettingPageHeader, SettingSelect } from "./settings-primitives";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/dialog-tabs";
import { OrbitSpinner } from "@/components/ui/orbit-spinner";
import { useI18n } from "@/lib/i18n";
import { orbitActions, useOrbitSelector } from "@/state/orbit-store";

const InstructionsSection = lazy(() =>
  import("./instructions-section").then((m) => ({ default: m.InstructionsSection })),
);
const HostRulesSection = lazy(() =>
  import("./host-rules-section").then((m) => ({ default: m.HostRulesSection })),
);
const HostMemorySection = lazy(() =>
  import("./host-memory-section").then((m) => ({ default: m.HostMemorySection })),
);

function ContextTabFallback() {
  return (
    <div className="flex min-h-[140px] w-full items-center justify-center">
      <OrbitSpinner size={16} />
    </div>
  );
}

type ContextTab = "instructions" | "rules" | "memory";

export function InstructionsMemorySection({
  hostId, tab, onTabChange,
}: {
  hostId: string | null;
  tab: ContextTab;
  onTabChange: (tab: ContextTab) => void;
}) {
  const { t } = useI18n();
  const target = useOrbitSelector((s) => s.instructionsTarget);
  const instructionGuard = useRef<InstructionsGuard>(null);
  const [headerActions, setHeaderActions] = useState<HTMLDivElement | null>(null);
  const [globalRulesHost, setGlobalRulesHost] = useState<string | null>(null);

  const workspaces = useSettingsWorkspaces(hostId, target?.hostId === hostId ? target.cwd : undefined);
  const workspace = workspaces[0]?.value ?? null;
  const isGlobal = tab === "rules" && (!workspace || globalRulesHost === hostId);
  const cwd = isGlobal ? "~" : workspace;
  const workspaceOptions = tab === "rules" && hostId
    ? [...workspaces, { value: "~", label: t("context.globalRules"), description: "~/.orbit/rules/" }]
    : workspaces;
  const requestChange = (change: () => void) => {
    if (instructionGuard.current) instructionGuard.current.beforeChange(change);
    else change();
  };

  return (
    <Tabs
      value={tab}
      onValueChange={(next) => {
        if (next === "instructions" || next === "rules" || next === "memory") {
          requestChange(() => onTabChange(next));
        }
      }}
      className="@container flex min-h-0 min-w-0 flex-1 flex-col gap-4"
    >
      <SettingPageHeader
        title={t("settings.nav4Instructions")}
        description={t("context.description")}
        action={<div ref={setHeaderActions} />}
      />
      <div className="flex shrink-0 flex-wrap items-center justify-between gap-3">
        <TabsList aria-label={t("settings.nav4Instructions")}>
          <TabsTrigger className="text-[13px]" value="instructions">{t("settings.subTabInstructions")}</TabsTrigger>
          <TabsTrigger className="text-[13px]" value="rules" disabled={!hostId}>{t("context.pathRules")}</TabsTrigger>
          <TabsTrigger className="text-[13px]" value="memory" disabled={!hostId}>{t("memory.title")}</TabsTrigger>
        </TabsList>
        <div data-setting-id="context.workspace" className="text-ink-muted flex min-w-0 items-center gap-2">
          <Folder aria-hidden className="size-[15px]" />
          <SettingSelect
            value={cwd}
            ariaLabel={t("context.workspace")}
            placeholder={t("context.workspace")}
            options={workspaceOptions}
            disabled={!workspaceOptions.length}
            onChange={(next) => requestChange(() => {
              if (!hostId) return;
              setGlobalRulesHost(next === "~" ? hostId : null);
              if (next !== "~") orbitActions.setInstructionsTarget({ hostId, cwd: next });
            })}
            triggerClassName="max-w-[260px] text-[13px]"
          />
        </div>
      </div>
      <TabsContent value="instructions" className="flex min-h-0 min-w-0 flex-1 flex-col">
        {tab === "instructions" && (
          <Suspense fallback={<ContextTabFallback />}>
            <InstructionsSection key={JSON.stringify([hostId, cwd])} hostId={hostId} cwd={cwd}
              headerActions={headerActions} ref={instructionGuard} />
          </Suspense>
        )}
      </TabsContent>
      <TabsContent value="rules">
        {tab === "rules" && hostId && (
          <Suspense fallback={<ContextTabFallback />}>
            <HostRulesSection key={JSON.stringify([hostId, cwd])} hostId={hostId} cwd={cwd ?? "~"} />
          </Suspense>
        )}
      </TabsContent>
      <TabsContent value="memory">
        {tab === "memory" && hostId && (
          <Suspense fallback={<ContextTabFallback />}>
            <HostMemorySection key={JSON.stringify([hostId, cwd])} hostId={hostId} cwd={cwd ?? ""} />
          </Suspense>
        )}
      </TabsContent>
    </Tabs>
  );
}
