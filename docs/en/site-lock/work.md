# Work networks

A work network owns its destinations before personal routing or site locks. Those destinations use its private WireGuard exit; an unavailable peer produces an error while protection remains in force.

## Requirements

Work networks target Windows and Linux. A compatible Helper and an already running personal TUN are required for activation. Import is available with TUN off. Open **Advanced → Work networks**; enable TUN and restart Core through Helper if the prerequisites are missing.

Work coverage accepts CIDRs and DNS suffixes. Personal keyword and regular-expression locks keep their existing Core-only status. A personal exclusion never overrides work coverage. An incompatible user IP exclusion prevents activation, and the error identifies its binding. Remove that exclusion before retrying.

On Linux, strict work also requires systemd 253 or newer. The installer provisions a root-protected public recovery file; systemd delegates its write descriptor to Helper. Missing, damaged or unverifiable mandatory recovery state blocks automatic traffic admission. Upgrading Helper preserves that state.

## Import and keys

Import a local WireGuard configuration with exactly one `[Interface]` and one `[Peer]`. Supported fields are `PrivateKey`, `Address`, `DNS`, `MTU`, `PublicKey`, `PresharedKey`, `Endpoint`, `AllowedIPs` and `PersistentKeepalive`. Scripts and unsupported directives are rejected. Use one explicit DNS resolver IP, optionally followed by search suffixes. At most one local address per IP family is supported.

Work coverage is inferred from non-default AllowedIPs and DNS suffixes. You can instead enter one CIDR or DNS suffix per line:

```text
10.60.0.0/16
fd60:1234::/48
corp.example
```

A full-tunnel configuration without a DNS suffix needs explicit work coverage. AllowedIPs must contain the work CIDRs and resolver. The peer endpoint must be outside the work coverage, including its resolved IP addresses. DNS suffixes use ASCII or punycode.

Import keeps the network disabled. Private and preshared keys go into the OS keystore: Secret Service on Linux and DPAPI on Windows. A locked or unavailable keystore stops import; there is no file fallback. Local device registration associates a key with its configuration and does not enroll it on a remote server.

## Activate and switch

Choose **Enable work protection**. Protection and connection are different states. During switching, both the previous and next work destinations can be completely blocked, including through the old peer, the new peer and personal routing. This is expected.

The new private exit opens only after Helper confirms the final system policy. Connection readiness requires a successful probe through that same generation. Without a custom HTTP probe, Core checks the corporate DNS resolver through the private exit. Personal profile health checks cannot authorize work traffic. A failed probe or unavailable peer never causes personal fallback.

To return work destinations to personal routing, explicitly choose **Disable work protection** and confirm. The previous work addresses are released at the approved system-policy boundary; the Core barrier stays closed until the transition completes.

## Restart and recovery

Core checks authoritative Helper state before opening traffic, including direct launch and autostart. An interrupted switch restores denial for the saved work coverage. An unavailable or unreadable Helper cannot be interpreted as an empty policy. Use **Resume work network** after restoring the prerequisites, or explicitly disable protection; disabling does not require the old WG key.

Safe Mode does not change the work policy. A dead Core may cause a DNS error, drop or timeout for work names. Work DNS must not reach a public upstream. A failure of Linux NFQUEUE can also temporarily interrupt personal DNS.

## Backup and deletion

Backups carry public work definitions only. They omit device registrations, keystore references and activation intent. Restoring merges definitions without replacing local active work state, even with the override restore strategy. It never activates a restored network.

Use **Attach WireGuard file** to provide credentials again. The file must match the saved public configuration. Disable protection before deleting the network that the current intent references. Deletion removes the local configuration and its key-store entry; it does not unregister a device on a remote server.

If this device has lost its own key, first disable work protection. Reattachment then creates a new local registration and keystore reference; it cannot silently replace the credentials of a recovered generation.

## Platform verification

Native Windows WFP/NRPT acceptance is required before release. Cross-compilation alone does not establish enforcement. Linux acceptance also checks the actual Helper, process ownership, kernel address and DNS rules, crash recovery and independent traffic witnesses.
