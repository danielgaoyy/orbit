---
title: Multi-Host Fleet & E2EE Relay
description: Connect Mac, Linux, and Cloud GPU daemons simultaneously with Happy-Eyeballs routing, self-hosted zero-knowledge Relay (TCP or Cloudflare Tunnel), Peer-Bridge multi-hop tunnels, and encrypted Orbit Cloud Sync.
---

Orbit treats **multi-host fleets as a first-class invariant**. Every workstation, Mac mini, Linux build server, or cloud GPU VM receives a unique host ID and static X25519 identity keypair. Orbit's Rust client core maintains concurrent connection pools and independent sequence cursors across every host simultaneously.

## Happy-Eyeballs smart routing

When any Orbit client connects to a paired host, it automatically races available transport routes and settles on the lowest-latency healthy link:

1. **Direct LAN / Loopback (`127.0.0.1:6868` or LAN IP)**: Sub-millisecond local or same-network WebSocket traffic.
2. **Tailscale / WireGuard / SSH Forward (`ssh+relay`)**: Direct encrypted private-network or SSH-tunneled links with enforced SSH host-key verification.
3. **Self-Hosted Zero-Knowledge Relay (BYOR)**: Automatic Off-LAN fallback when you leave the office or switch to cellular data on mobile.

## Self-hosted Zero-Knowledge Relay (`< 6 MB`)

Because `orbit relay` is bundled inside the same static `orbit` binary, deploying your own private relay takes one command — either over a public TCP port or behind a zero-inbound-port Cloudflare Tunnel:

```bash
# Option A: Zero inbound firewall ports via Cloudflare Tunnel (Quick or Named Tunnel)
orbit relay tunnel --port 7878 --allow-pubkey <HOST_1_PUBKEY>

# Option B: Direct public TCP port on a cloud VM or bastion host
orbit relay up --port 7878 --allow-pubkey <HOST_1_PUBKEY> --allow-pubkey <HOST_2_PUBKEY>
```

Attach each host in your fleet:

```bash
# Attach by hostname:port, tunnel URL, or auto-provision over an ~/.ssh/config alias
orbit use-relay relay.example.com:7878
```

### Why the Relay is truly zero-knowledge

- **End-to-end Noise encryption**: Client-to-daemon traffic traversing the relay is encrypted with `Noise_NKpsk0_25519_ChaChaPoly_SHA256` (`orbit-relay-e2ee/2`) using a 32-byte PSK derived from the host's pairing secret and contributory X25519 DH validation.
- **Control channel Proof-of-Possession**: Daemons authenticate their control channel via 1-RTT `Noise_NK` PoP (`orbit-relay-pop/1`) and attach tunnels via HMAC-SHA256, preventing spoofed registrations.
- **Optional `fleet_token` admission**: Gate WebSocket upgrades with constant-time Bearer token validation (`--fleet-token-stdin`, stored `0600` and redacted from logs and UI).
- **Blind forwarding**: The relay routes strictly opaque ciphertext frames. It cannot read prompts, code diffs, terminal streams, or credentials.

## Peer-Bridge multi-hop E2EE tunneling

Some build servers or lab GPUs sit inside isolated corporate LANs with no direct inbound route and no outbound relay access. Orbit solves this with **Peer-Bridged Multi-Hop E2EE Tunneling**:

- Any reachable Orbit daemon exposes an `Origin`-validated, concurrency-bounded `/ws/e2ee` endpoint.
- When acting as a bridge, the intermediate host dials **only** targets explicitly allowlisted in its paired mesh directory (eliminating SSRF).
- Your client performs a direct `Noise_NKpsk0` mutual handshake with the isolated target daemon; the intermediate bridge forwards opaque encrypted bytes and never learns target secrets or plaintext.

## Zero-Knowledge Cloud Sync & Auto-Scoped Fleet Mesh

Sync your fleet host directory, relay routes, project pins, and cross-device UI preferences across Desktop, Web, and Mobile with 1-click GitHub or Google sign-in:

```bash
orbit login --mesh    # 1-click GitHub or Google OAuth sign-in (or scan a Device Link QR)
orbit sync --mesh     # Pull/merge encrypted vault changes and converge mesh peers
```

- **Local client-side encryption**: Your vault is Zstd-compressed and encrypted locally with **AES-256-GCM** before uploading to Orbit Cloud Sync (Cloudflare Workers + D1). Instant Unlock provides zero-passphrase onboarding by default, and security-conscious users can switch to manual-only **Argon2id** passphrase entry at any time.
- **Unlimited devices & 1-Scan Device Link QR**: Each device receives an independent 365-day sliding session (`orb_v1_...`) with zero GitHub 10-token cap, and signed-in devices can export a self-contained `orbit://sync-login?v=2&p=...` QR/URI to onboard new devices in one step.
- **Auto-Scoped Fleet Mesh**: Shared build machines isolate each user's mesh logically using per-mesh identifiers and revocable least-privilege **Scoped Mesh Tokens**, ensuring peer daemons never receive a host's master pairing secret.
- **Adaptive heartbeats & fast network handoff**: Clients run active keepalive watchdogs and preempt stalled dials immediately on Wi-Fi/cellular switches so Off-LAN mobile sessions reconnect without stalling.
