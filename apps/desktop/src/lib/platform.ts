let nativePlatform = "";
export function hydrateDesktopPlatform(platform: string) {
  nativePlatform = platform;
  applyPlatformClasses();
}

function platformName() {
  return nativePlatform || (typeof navigator === "undefined" ? "" : navigator.platform || navigator.userAgent);
}

export const isMacDesktop = () => /Mac|darwin|iPhone|iPad|iPod/i.test(platformName());
export const isWindowsDesktop = () => /^(Win)|Windows NT/i.test(platformName());
export const isLinuxDesktop = () => /Linux/i.test(platformName()) && !isWindowsDesktop();

export function applyPlatformClasses() {
  if (typeof document === "undefined") return;
  const classes = document.documentElement.classList;
  classes.toggle("orbit-mac", isMacDesktop());
  classes.toggle("orbit-windows", isWindowsDesktop());
  classes.toggle("orbit-linux", isLinuxDesktop());
}
