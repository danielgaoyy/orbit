export type DetectedPlatform = "mac" | "linux" | "mobile" | "other";

/**
 * Single source of truth for client OS detection across the landing & download pages.
 * Detects macOS for direct `.dmg` download, Linux for static CLI links, and phones/tablets
 * for native mobile client downloads.
 */
export function detectClientPlatform(): DetectedPlatform {
  const nav = navigator as Navigator & { userAgentData?: { platform?: string; mobile?: boolean } };
  const ua = (navigator.userAgent || "").toLowerCase();
  if (nav.userAgentData?.mobile || /iphone|ipad|ipod|android|harmonyos|mobile/.test(ua)) {
    return "mobile";
  }
  const raw = (nav.userAgentData?.platform || navigator.platform || ua).toLowerCase();
  if (raw.includes("mac")) return "mac";
  if (raw.includes("linux")) return "linux";
  return "other";
}

export function hydrateOsDownloadButtons(root: ParentNode, platform: DetectedPlatform): void {
  root.querySelectorAll<HTMLAnchorElement>("[data-os-download]").forEach((anchor) => {
    let href: string | undefined;
    let label: string | undefined;
    if (platform === "mac") {
      href = anchor.dataset.hrefMac;
      label = anchor.dataset.labelMac;
    } else if (platform === "linux") {
      href = anchor.dataset.hrefLinux;
      label = anchor.dataset.labelLinux;
    } else if (platform === "mobile") {
      href = anchor.dataset.hrefMobile || anchor.dataset.hrefMac;
      label = anchor.dataset.labelMobile || anchor.dataset.labelMac;
    }
    if (href) anchor.href = href;
    const span = anchor.querySelector<HTMLElement>("[data-os-label]");
    if (span && label) span.textContent = label;
  });
}
