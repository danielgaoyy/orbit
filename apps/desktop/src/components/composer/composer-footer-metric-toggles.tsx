import { memo } from "react";
import { Check } from "lucide-react";
import {
  COMPOSER_FOOTER_METRIC_KEYS,
  type ComposerFooterMetricKey,
  type ComposerFooterMetricsPref,
  isComposerFooterMetricsCustomized,
} from "@/lib/composer-footer-prefs";
import { type MessageKey, useI18n } from "@/lib/i18n";
import { cn } from "@/lib/utils";
import { orbitActions } from "@/state/orbit-store";

export const COMPOSER_FOOTER_METRIC_LABEL_KEYS: Readonly<
  Record<ComposerFooterMetricKey, MessageKey>
> = {
  tps: "composer.telemetryMetricTps",
  ttft: "composer.telemetryMetricTtft",
  tokens: "composer.telemetryMetricTokens",
  cache: "composer.telemetryMetricCache",
  cost: "composer.telemetryMetricCost",
  quota: "composer.telemetryMetricQuota",
  branch: "composer.telemetryMetricBranch",
  context: "composer.telemetryMetricContext",
};

/**
 * Shared monochrome toggle pill group for configuring visible Composer Footer metrics.
 * Shared between `ComposerTelemetryPill`'s quick-customize popover and `AppearanceSection`.
 */
export const ComposerFooterMetricToggles = memo(function ComposerFooterMetricToggles({
  prefs,
  variant = "popover",
  hideNonTelemetryItems = false,
}: {
  prefs: Readonly<ComposerFooterMetricsPref>;
  variant?: "popover" | "settings";
  hideNonTelemetryItems?: boolean;
}) {
  const { t } = useI18n();
  const isSettings = variant === "settings";
  const keys = hideNonTelemetryItems
    ? COMPOSER_FOOTER_METRIC_KEYS.filter(
        (k) => k !== "quota" && k !== "branch" && k !== "context",
      )
    : COMPOSER_FOOTER_METRIC_KEYS;

  return (
    <div className={cn("flex flex-wrap items-center", isSettings ? "gap-1.5" : "gap-1")}>
      {keys.map((key) => {
        const active = prefs[key];
        return (
          <button
            key={key}
            type="button"
            aria-pressed={active}
            onClick={() => orbitActions.setComposerFooterMetrics({ [key]: !active })}
            className={cn(
              "inline-flex cursor-pointer items-center border transition-colors select-none",
              isSettings
                ? "h-[28px] gap-1.5 rounded-[7px] px-2.5 text-[12px]"
                : "h-[22px] gap-1 rounded-[6px] px-1.5 text-[11px]",
              active
                ? "border-border-strong bg-surface-recessed text-ink-primary font-medium"
                : "border-border-subtle text-ink-muted hover:border-border-default hover:text-ink-primary hover:bg-surface-recessed/50 bg-transparent",
            )}
          >
            {active && (
              <Check
                className={cn(
                  "shrink-0 stroke-[2.2]",
                  isSettings ? "size-[12px]" : "size-[10.5px]",
                )}
              />
            )}
            <span>{t(COMPOSER_FOOTER_METRIC_LABEL_KEYS[key])}</span>
          </button>
        );
      })}
      {isSettings && isComposerFooterMetricsCustomized(prefs) && (
        <button
          type="button"
          onClick={() => orbitActions.resetComposerFooterMetrics()}
          className="text-ink-muted hover:text-ink-primary inline-flex h-[28px] cursor-pointer items-center px-2 text-[12px] transition-colors"
        >
          {t("composer.telemetryReset")}
        </button>
      )}
    </div>
  );
});
