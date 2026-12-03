import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, it } from "node:test";

describe("inline alert & notice first-line icon vertical alignment", () => {
  it("aligns ContextBanner inline icons with the first text line via items-start and h-[1lh] while keeping strip centered", () => {
    const bannerSrc = readFileSync(resolve(import.meta.dirname, "context-banner.tsx"), "utf8");
    assert.match(bannerSrc, /min-h-\[32px\] items-start rounded-\[10px\] px-3 py-1\.5 leading-\[1\.45\]/);
    assert.match(bannerSrc, /isStrip \? "items-center" : "items-start"/);
    assert.match(bannerSrc, /!isStrip && "h-\[1lh\]"/);
    assert.match(bannerSrc, /!isStrip && "min-h-\[1lh\]"/);
    assert.match(bannerSrc, /isStrip \? "truncate" : "break-words"/);
  });

  it("renders coalesced StageNoticeSegment retry states with first-line icon alignment and static settled icons", () => {
    const stageCardSrc = readFileSync(
      resolve(import.meta.dirname, "../stage/stage-turn-card.tsx"),
      "utf8",
    );
    assert.match(stageCardSrc, /stage\.apiRetryRecoveredOne/);
    assert.match(stageCardSrc, /stage\.apiRetryRecoveredMany/);
    assert.match(stageCardSrc, /stage\.retryingApiError/);
    assert.match(stageCardSrc, /stage\.retryAttemptCount/);
    assert.match(stageCardSrc, /<span className="flex h-\[1lh\] shrink-0 items-center">/);
    assert.match(stageCardSrc, /isLiveTrailing={isTurnActive && isLastSeg}/);
  });
});
