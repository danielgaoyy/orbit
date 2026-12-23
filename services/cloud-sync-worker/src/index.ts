import { relayRoute } from "./relay-routes.ts";
import {
  authenticateBearer,
  handleAuthAuthorize,
  handleAuthCallback,
  handleAuthPoll,
  handleAuthStart,
  handleGetMe,
  handleLogout,
  isProviderConfigured,
  jsonResponse,
} from "./auth.ts";
import { renderLegalPage } from "./html.ts";
import type { Env, WorkerExecutionContextLike } from "./types.ts";
import {
  handleDeleteAutoKey,
  handleGetAutoKey,
  handleGetVault,
  handleGetVaultBundle,
  handlePutAutoKey,
  handlePutVault,
} from "./vault.ts";

export async function handleRequest(
  request: Request,
  env: Env,
  ctx: WorkerExecutionContextLike,
): Promise<Response> {
  const url = new URL(request.url);
  const path = url.pathname.replace(/\/+$/, "") || "/";
  const method = request.method.toUpperCase();

  try {
    if (path.startsWith("/v1/relay-routes/")) {
      return await relayRoute(request, env, path.slice("/v1/relay-routes/".length));
    }

    // Public health & capability discovery
    if (method === "GET" && (path === "/" || path === "/v1/health")) {
      return jsonResponse({
        ok: true,
        service: "orbit-cloud-sync",
        version: 1,
        providers: {
          github: isProviderConfigured(env, "github"),
          google: isProviderConfigured(env, "google"),
        },
      });
    }

    if (method === "GET" && path === "/privacy") {
      return renderLegalPage("privacy");
    }
    if (method === "GET" && path === "/terms") {
      return renderLegalPage("terms");
    }

    // Public OAuth browser flow endpoints
    if (method === "POST" && path === "/v1/auth/start") {
      return await handleAuthStart(request, env, ctx);
    }
    if (method === "GET" && path === "/v1/auth/authorize") {
      return await handleAuthAuthorize(request, env);
    }
    if (method === "GET" && path === "/v1/auth/callback/github") {
      return await handleAuthCallback("github", request, env, ctx);
    }
    if (method === "GET" && path === "/v1/auth/callback/google") {
      return await handleAuthCallback("google", request, env, ctx);
    }
    if (method === "POST" && path === "/v1/auth/poll") {
      return await handleAuthPoll(request, env);
    }

    // Authenticated endpoints (Bearer orb_v1_...)
    if (
      path === "/v1/me" ||
      path === "/v1/auth/logout" ||
      path === "/v1/vault" ||
      path === "/v1/vault/key" ||
      path === "/v1/vault/bundle"
    ) {
      const session = await authenticateBearer(request, env, ctx);
      if (!session) {
        return jsonResponse(
          { error: "unauthorized", message: "Invalid or expired Orbit Cloud session" },
          401,
        );
      }

      if (method === "GET" && path === "/v1/me") {
        return await handleGetMe(session);
      }
      if (method === "POST" && path === "/v1/auth/logout") {
        return await handleLogout(request, env, session);
      }
      if (method === "GET" && path === "/v1/vault") {
        return await handleGetVault(request, env, session);
      }
      if ((method === "PUT" || method === "PATCH") && path === "/v1/vault") {
        return await handlePutVault(request, env, session);
      }
      if (method === "GET" && path === "/v1/vault/key") {
        return await handleGetAutoKey(env, session);
      }
      if (method === "PUT" && path === "/v1/vault/key") {
        return await handlePutAutoKey(request, env, session);
      }
      if (method === "DELETE" && path === "/v1/vault/key") {
        return await handleDeleteAutoKey(env, session);
      }
      if (method === "GET" && path === "/v1/vault/bundle") {
        return await handleGetVaultBundle(request, env, session);
      }
      return jsonResponse({ error: "method_not_allowed", message: "Method not allowed" }, 405);
    }

    return jsonResponse({ error: "not_found", message: "Endpoint not found" }, 404);
  } catch (err) {
    console.error("Unhandled Orbit Cloud Sync Worker error:", err);
    return jsonResponse(
      { error: "internal_error", message: "Internal sync service error" },
      500,
    );
  }
}

export default {
  fetch(request: Request, env: Env, ctx: WorkerExecutionContextLike): Promise<Response> {
    return handleRequest(request, env, ctx);
  },
};
