function escapeHtml(raw: string): string {
  return raw
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function renderAuthResultPage(opts: {
  ok: boolean;
  title: string;
  subtitle: string;
  accountLabel?: string;
}): Response {
  const badgeColor = opts.ok ? "#0F7B55" : "#C8283B";
  const badgeBg = opts.ok ? "rgba(15, 123, 85, 0.12)" : "rgba(200, 40, 59, 0.12)";
  const icon = opts.ok ? "&#10003;" : "!";
  const accountHtml = opts.accountLabel
    ? `<div class="account">${escapeHtml(opts.accountLabel)}</div>`
    : "";

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${escapeHtml(opts.title)} — Orbit</title>
  <style>
    :root { color-scheme: light dark; }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      min-height: 100vh;
      display: grid;
      place-items: center;
      padding: 24px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #121318;
      color: #F1F2F7;
    }
    @media (prefers-color-scheme: light) {
      body { background: #F5F6F8; color: #14161D; }
      .card { background: #FFFFFF; border-color: #E4E6EE; }
      .sub { color: #4A5060; }
      .account { background: #F5F6F8; border-color: #E4E6EE; color: #14161D; }
    }
    .card {
      width: 100%;
      max-width: 420px;
      border-radius: 16px;
      border: 1px solid #2A2D39;
      background: #1C1E26;
      padding: 28px 24px;
      text-align: center;
      box-shadow: 0 12px 36px rgba(0, 0, 0, 0.18);
    }
    .badge {
      width: 48px;
      height: 48px;
      border-radius: 999px;
      margin: 0 auto 16px;
      display: grid;
      place-items: center;
      font-size: 22px;
      font-weight: 700;
      color: ${badgeColor};
      background: ${badgeBg};
    }
    h1 { margin: 0 0 8px; font-size: 19px; font-weight: 600; letter-spacing: -0.01em; }
    .sub { margin: 0; font-size: 14px; line-height: 1.55; color: #B2B6C7; }
    .account {
      margin: 16px auto 0;
      display: inline-block;
      padding: 6px 12px;
      border-radius: 999px;
      border: 1px solid #2F3342;
      background: #121318;
      font-size: 13px;
      font-weight: 500;
      color: #F1F2F7;
    }
  </style>
</head>
<body>
  <main class="card">
    <div class="badge" aria-hidden="true">${icon}</div>
    <h1>${escapeHtml(opts.title)}</h1>
    <p class="sub">${escapeHtml(opts.subtitle)}</p>
    ${accountHtml}
  </main>
</body>
</html>`;

  return new Response(html, {
    status: opts.ok ? 200 : 400,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
      "X-Frame-Options": "DENY",
      "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    },
  });
}

export function renderLegalPage(kind: "privacy" | "terms"): Response {
  const isPrivacy = kind === "privacy";
  const title = isPrivacy ? "Privacy Policy" : "Terms of Service";
  const body = isPrivacy
    ? `
      <p><strong>Orbit Cloud Sync</strong> provides end-to-end encrypted multi-device configuration synchronization for Orbit clients.</p>
      <h2>What We Collect</h2>
      <ul>
        <li><strong>Account Identity</strong>: When you sign in with GitHub (<code>read:user</code>) or Google (<code>openid email profile</code>), we store only your provider subject ID, display handle/email, display name, and avatar URL to identify your account. One-shot GitHub OAuth access tokens are revoked immediately after sign-in.</li>
        <li><strong>Encrypted Vault Blobs</strong>: Your paired host directory, project pins, and preferences are compressed and encrypted on your device using AES-256-GCM before upload. The sync service stores opaque ciphertext and cannot inspect plaintext contents when manual passphrase mode is enabled.</li>
        <li><strong>Device Sessions</strong>: Each signed-in device receives an independent bearer token stored only as a SHA-256 hash with a 365-day sliding expiration. Signing out revokes that device session.</li>
      </ul>
      <h2>Data Sharing &amp; Retention</h2>
      <p>We never sell, rent, or share user data with third parties. Data is stored in Cloudflare D1 solely to synchronize your Orbit devices. Contact: <code>daniel.gaoyy@gmail.com</code>.</p>
    `
    : `
      <p><strong>Orbit Cloud Sync</strong> is an optional synchronization backend for the open-source Orbit control plane (MIT / Apache-2.0).</p>
      <h2>Use of Service</h2>
      <ul>
        <li>The service is provided on an "as is" and "as available" basis without warranty of any kind.</li>
        <li>You are responsible for safeguarding your sync passphrase / recovery key if you enable manual passphrase mode; lost passphrases cannot be recovered by the service.</li>
        <li>Abuse, automated scraping, or attempts to disrupt service availability may result in rate limiting or session revocation.</li>
      </ul>
      <h2>Contact</h2>
      <p>For questions or data deletion requests, contact <code>daniel.gaoyy@gmail.com</code> or visit the Orbit repository on GitHub.</p>
    `;

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${escapeHtml(title)} — Orbit Cloud Sync</title>
  <style>
    :root { color-scheme: light dark; }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      padding: 40px 20px;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: #121318;
      color: #F1F2F7;
      line-height: 1.65;
    }
    @media (prefers-color-scheme: light) {
      body { background: #F5F6F8; color: #14161D; }
      main { background: #FFFFFF; border-color: #E4E6EE; }
      p, li { color: #3A4050; }
      code { background: #F0F2F5; color: #14161D; }
    }
    main {
      max-width: 680px;
      margin: 0 auto;
      border-radius: 16px;
      border: 1px solid #2A2D39;
      background: #1C1E26;
      padding: 32px 28px;
    }
    h1 { margin: 0 0 12px; font-size: 24px; letter-spacing: -0.02em; }
    h2 { margin: 24px 0 8px; font-size: 16px; }
    p, li { font-size: 14px; color: #C2C6D6; }
    ul { padding-left: 20px; }
    code {
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size: 12px;
      padding: 2px 6px;
      border-radius: 6px;
      background: #121318;
    }
  </style>
</head>
<body>
  <main>
    <h1>${escapeHtml(title)}</h1>
    ${body}
  </main>
</body>
</html>`;

  return new Response(html, {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "public, max-age=3600",
      "X-Content-Type-Options": "nosniff",
      "X-Frame-Options": "DENY",
      "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    },
  });
}
