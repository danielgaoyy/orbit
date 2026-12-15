import path from "node:path";
import { fileURLToPath } from "node:url";
import { withChrome, withPage } from "../../desktop/scripts/chrome.mjs";

const webDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const distDir = path.join(webDir, "dist");

function readSnapshot(cdp) {
  return cdp.send("Runtime.evaluate", {
    awaitPromise: true,
    returnByValue: true,
    expression: "(async () => {\n" +
      "  await navigator.serviceWorker.ready;\n" +
      "  const deadline = Date.now() + 12000;\n" +
      "  while ((!document.querySelector('main form input[type=password]') || !navigator.serviceWorker.controller) && Date.now() < deadline) {\n" +
      "    await new Promise(resolve => setTimeout(resolve, 50));\n" +
      "  }\n" +
      "  await document.fonts.ready;\n" +
      "  const cacheNames = (await caches.keys()).filter(name => name.startsWith('orbit-pwa-'));\n" +
      "  const cache = cacheNames.length ? await caches.open(cacheNames[0]) : null;\n" +
      "  const requests = cache ? await cache.keys() : [];\n" +
      "  const wasmRequest = requests.find(request => new URL(request.url).pathname.endsWith('.wasm'));\n" +
      "  const wasmResponse = wasmRequest && await cache.match(wasmRequest);\n" +
      "  const wasmBuffer = wasmResponse ? await wasmResponse.arrayBuffer() : null;\n" +
      "  const wasmDigest = wasmBuffer ? await crypto.subtle.digest('SHA-256', wasmBuffer) : null;\n" +
      "  const wasmSha256 = wasmDigest ? Array.from(new Uint8Array(wasmDigest), byte => byte.toString(16).padStart(2, '0')).join('') : null;\n" +
      "  return {\n" +
      "    controlled: !!navigator.serviceWorker.controller,\n" +
      "    cacheCount: cacheNames.length,\n" +
      "    assetCount: requests.length,\n" +
      "    wasmBytes: wasmBuffer ? wasmBuffer.byteLength : 0,\n" +
      "    wasmSha256,\n" +
      "    passwordInput: !!document.querySelector('main form input[type=password]'),\n" +
      "    qrInput: !!document.querySelector('main form input[type=file]'),\n" +
      "    submitDisabled: document.querySelector('main form button[type=submit]')?.disabled === true,\n" +
      "    alert: !!document.querySelector('[role=alert]'),\n" +
      "    heading: document.querySelector('main form h1')?.textContent?.trim() ?? null\n" +
      "  };\n" +
      "})()",
  });
}

function assertSnapshot(result, phase) {
  if (result.exceptionDetails) {
    throw new Error(phase + " browser evaluation failed: " + result.exceptionDetails.text);
  }
  const value = result.result?.value;
  if (
    !value?.controlled || value.cacheCount !== 1 || value.assetCount === 0 ||
    value.wasmBytes === 0 || !value.wasmSha256 || !value.passwordInput || !value.qrInput ||
    !value.submitDisabled || value.alert || !value.heading
  ) {
    throw new Error(phase + " PWA state is incomplete: " + JSON.stringify(value));
  }
  return value;
}

await withChrome(distDir, async ({ port, serverUrl, server }) => {
  await withPage(port, async (cdp) => {
    const pageErrors = [];
    await cdp.send("Page.enable");
    await cdp.send("Runtime.enable");
    cdp.on("Runtime.exceptionThrown", (event) => {
      pageErrors.push(event?.exceptionDetails?.text || "Unknown browser exception");
    });
    cdp.on("Runtime.consoleAPICalled", (event) => {
      if (event.type === "error") pageErrors.push("console.error was called");
    });

    const initialLoad = cdp.waitForEvent("Page.loadEventFired", 20_000);
    const navigation = await cdp.send("Page.navigate", { url: serverUrl });
    if (navigation.errorText) throw new Error("Online navigation failed: " + navigation.errorText);
    await initialLoad;
    const online = assertSnapshot(await readSnapshot(cdp), "Online");
    if (pageErrors.length) throw new Error("Online browser errors: " + pageErrors.join(" | "));

    server.closeAllConnections();
    await new Promise((resolve, reject) => {
      server.close((error) => error ? reject(error) : resolve());
    });
    let serverUnavailable = false;
    try {
      await fetch(serverUrl, { signal: AbortSignal.timeout(2000) });
    } catch {
      serverUnavailable = true;
    }
    if (!serverUnavailable) throw new Error("Static server still responds after shutdown.");

    await cdp.send("Network.enable");
    await cdp.send("Network.emulateNetworkConditions", {
      offline: true,
      latency: 0,
      downloadThroughput: 0,
      uploadThroughput: 0,
    });
    const offlineLoad = cdp.waitForEvent("Page.loadEventFired", 20_000);
    await cdp.send("Page.reload");
    await offlineLoad;
    const offline = assertSnapshot(await readSnapshot(cdp), "Offline");
    if (pageErrors.length) throw new Error("Browser errors: " + pageErrors.join(" | "));
    if (
      online.assetCount !== offline.assetCount || online.wasmBytes !== offline.wasmBytes ||
      online.wasmSha256 !== offline.wasmSha256
    ) {
      throw new Error("Offline cache differs from the online cache: " + JSON.stringify({ online, offline }));
    }

    console.log(
      "PASS Web PWA online and offline: " + offline.assetCount +
      " cached assets, " + offline.wasmBytes + " WASM bytes (SHA-256 " +
      offline.wasmSha256.slice(0, 12) + "), pairing UI rendered without browser errors",
    );
  }, 20_000);
});
