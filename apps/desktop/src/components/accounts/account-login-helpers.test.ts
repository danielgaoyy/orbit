import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  hasLoopbackOAuthCallback,
  isRemoteLoopbackManualFallback,
  shouldAutoOpenLoginUrl,
} from "./account-login-helpers.ts";

describe("account-login-helpers", () => {
  it("detects loopback redirect_uri and callback_url on HTTPS OAuth URLs only", () => {
    assert.equal(
      hasLoopbackOAuthCallback(
        "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback&state=xyz",
      ),
      true,
    );
    assert.equal(
      hasLoopbackOAuthCallback(
        "https://openrouter.ai/auth?callback_url=http%3A%2F%2F127.0.0.1%3A40467%2Fcallback%2Fnonce",
      ),
      true,
    );
    assert.equal(
      hasLoopbackOAuthCallback(
        "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fcallback",
      ),
      true,
    );
    assert.equal(
      hasLoopbackOAuthCallback(
        "https://claude.ai/oauth/authorize?redirect_uri=https%3A%2F%2Fconsole.anthropic.com%2Foauth%2Fcode%2Fcallback",
      ),
      false,
    );
    assert.equal(
      hasLoopbackOAuthCallback("https://auth.openai.com/codex/device"),
      false,
    );
    assert.equal(
      hasLoopbackOAuthCallback(
        "http://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback",
      ),
      false,
    );
    assert.equal(
      hasLoopbackOAuthCallback(
        "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A80%2Foauth2callback",
      ),
      false,
    );
  });

  it("auto-opens when desktop relay is active or host is local, and waits for click on manual remote loopback fallback", () => {
    const loopbackUrl =
      "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback&state=1";
    const anthropicManualCodeUrl =
      "https://claude.ai/oauth/authorize?code=true&redirect_uri=https%3A%2F%2Fconsole.anthropic.com%2Foauth%2Fcode%2Fcallback";

    // Desktop remote host with active client-side loopback relay (needs_code_input=false)
    assert.equal(
      isRemoteLoopbackManualFallback({ auth_url: loopbackUrl, needs_code_input: false }, false),
      false,
    );
    assert.equal(
      shouldAutoOpenLoginUrl({ auth_url: loopbackUrl, needs_code_input: false }, false),
      true,
    );

    // Web / port-collision remote fallback (needs_code_input=true + loopback URL)
    assert.equal(
      isRemoteLoopbackManualFallback({ auth_url: loopbackUrl, needs_code_input: true }, false),
      true,
    );
    assert.equal(
      shouldAutoOpenLoginUrl({ auth_url: loopbackUrl, needs_code_input: true }, false),
      false,
    );

    // Local host always auto-opens
    assert.equal(
      isRemoteLoopbackManualFallback({ auth_url: loopbackUrl, needs_code_input: false }, true),
      false,
    );
    assert.equal(
      shouldAutoOpenLoginUrl({ auth_url: loopbackUrl, needs_code_input: false }, true),
      true,
    );

    // Non-loopback manual code flow (e.g. Anthropic PKCE) still auto-opens
    assert.equal(
      isRemoteLoopbackManualFallback(
        { auth_url: anthropicManualCodeUrl, needs_code_input: true },
        false,
      ),
      false,
    );
    assert.equal(
      shouldAutoOpenLoginUrl({ auth_url: anthropicManualCodeUrl, needs_code_input: true }, false),
      true,
    );
  });
});
