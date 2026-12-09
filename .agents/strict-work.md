# Strict work network on Windows and Linux

The [implementation checkpoint](strict-work-checkpoint.md) records the current checkout, verification results and work deferred to native Windows.

P1a acceptance contract. The first activation requires a running personal TUN. Importing a file does not activate the network or bootstrap TUN. The maintainer authorized preparing P1b now, including schema 28, migrations from 26/27, keystore, local WireGuard import, backup/restore, UI, localization and public documentation. Native Windows acceptance remains a release gate.

## Switching from A to B

An empty A means activation. An empty B means deactivation. U contains the CIDRs and DNS suffixes of both A and B. Matching a work destination takes precedence over every user policy and exception.

| Step | Required outcome |
| --- | --- |
| Prepare | Validate device registration, effective user locks and their revisions, actual TUN identity, both Helper capabilities and limits for U and B. Persist intent and public recovery inputs. A continues to operate on failure. Before the first host guard mutation, durably set the recovery-required marker that the native Core can read independently of Flutter. |
| Host covers U | Helper installs and reads back address and DNS coverage for U. B is still switching. |
| Core closes U | Refuse new operations and revoke existing TCP, UDP and DNS operations for U across every exit. Drain writes and publications, including old WG transport work, queued datagrams, singleflight, retry and refresh. T0 occurs once the host and Core acknowledgements are both persisted. At T0 the generation is armed. No new payload may enter the OS through A, B or personal. The peer can still receive a payload submitted to the OS before T0. |
| Stage B | Create the private WorkExit with one explicit WG peer, work resolver and fresh cache epoch under the closed barrier. Any failure keeps U closed. |
| Host commits B | Helper verifies B on the host. This is the authorized release of host coverage for A minus B. Core still denies U. Reconcile an unknown result by reading the persisted generation, digest and observed layers. |
| Core opens B | Permit B exclusively through its generation's WorkExit and return A minus B to personal routing. Ready requires a successful work probe through this same generation. After confirmed deactivation remove the recovery-required marker. |

A WorkClaim returns outside, refuse or admit to the current generation's WorkExit. It runs before user site locks. An unavailable peer yields an error while WorkClaim retains ownership. WorkExit stays outside AllProxies. The user's sitelock.Exit format and personal health checks keep their existing meaning. The generation controls sending permission. Report generation, coverage, exit status and refusal reason without secrets.

Core must reject unauthorized internal requests for U. Check Global, Direct, SpecialProxy, delay tests, provider downloads and refresh, including stale references. Admission and registration share a synchronization point. Each operation carries its admission through queued sends, DNS upstream requests and cache/client publication.

## Host policy and recovery

* On Windows verify the effective NRPT namespaces and RainClash resolver, the actual interface and WFP filter conditions. On Linux verify the nftables ruleset, bound NFQUEUE and digest of the installed suffix matcher.
* A system query for a work name reaches Core's resolver while available. With Core down the query can fail, drop or time out. The public upstream must never receive it. Personal DNS remains usable with a healthy Helper. A failed Linux queue can interrupt personal DNS.
* The work PUT and GET report generation, phase, digest, and independent address, DNS and persistence acknowledgements. A lost response leaves the outcome unknown. A legacy site-lock PUT or DELETE can edit only the user's contribution. Removing work protection preserves user protection.
* Prepare rejects an effective user IP exception that the host cannot reproduce and identifies its binding. With work active, reject the incompatible edit and retain the active policy. Keyword and regex bindings can remain core-only where they preserve work coverage. Report user and work enforcement independently.
* The protected Helper journal holds the full public A and B, generation, phase and digest, without keys. The app database owns intent and registration. Every native desktop launch path, including direct and autostart, checks the recovery-required marker. With the marker present, keep traffic admission closed until the authoritative state is verified. Restore denial for U before opening personal listeners after an incomplete transition. Unreadable state cannot authorize personal traffic. Ordinary installations retain their previous launch behavior.
* An enabled transition also commits `peerDigest`: SHA-256 of versioned public WG identity and transport configuration, including the device public key derived from the submitted private key. Endpoint, resolver, local addresses, AllowedIPs, server public key, MTU and keepalive are bound. Private and preshared keys and secret fingerprints never enter the journal. Core recomputes the binding before every switch or replay; a different binding cannot reuse the persisted generation, including after Core restart. Off carries no peer binding and needs no old secret.
* Native acceptance exercises activation, switching, deactivation, Safe Mode and restart at each boundary, including between firewall, DNS and durable writes. Include first activation, stale requests, lost acknowledgements and replay. Check send times on the local host and IDs observed at independent endpoints on both platforms.

The Linux witness topology and positive controls are under `tool/rain_lab/strict_work/`. Their simulated phase markers qualify the observers. Platform enforcement needs native runs with the actual Core, coordinator and privileged Helper.

## Implementation status and resumption

Native Windows acceptance is required for P1a. The maintainer deferred it to a later Windows session and authorized implementing P1b in this checkout.

Core exposes prepare, submit and status through the production desktop protocol. Prepare reads the authenticated Helper journal, verifies actual TUN identity, effective lock compatibility, peer configuration and host limits for U and B. The application durably commits and reads back the public intent before submit. Core validates the prepared snapshot, including the immutable registration and transport binding. Startup checks the Helper before opening IPC. During recovery Core installs the saved denial, then permits personal bootstrap with extensions paused. Explicit off can release recovered coverage without the old key or a working TUN.

The Core operation barrier retires terminal transport domains before staging the private WireGuard exit and corporate resolver. The TUN stack rotates while preserving the interface identity. Core checks work claims before user routing and fences old TCP, UDP and DNS work at admission, sending and publication. Background providers, subscriptions, GEO downloads, Telegram, controllers and extensions retain their transport ownership. Strict activation refuses profiles with extension proxies and a Core that has already run extension code. Linux also checks the Helper cgroup for unmanaged descendants before work mutations.

The current generation's private WorkExit runs the connection probe through its own DNS and transport. An explicit HTTP probe must target B and may not redirect or carry credentials or query parameters. The default probe is a corporate DNS SOA or PTR check. A peer failure keeps the work claim in force. The public status separates host acknowledgements, Core admission, exit and readiness.

On Linux the installer provisions a root-owned public recovery file at `/var/lib/rainclash-helper/<uid>/recovery-state`. systemd 253 or newer delegates that file via `OpenFile=`. The Helper validates the descriptor and keeps only NET_ADMIN and NET_RAW. Its two checksummed slots distinguish interrupted writes from damaged committed state. Core checks the live Unix peer against the protected writer identity, process start time and capabilities. An absent, corrupt or unverifiable mandatory record keeps admission closed. Windows uses a protected Program Files record and authenticates the exact TCP server PID against the running LocalSystem service in SCM.

The Linux DNS guard matches UDP queries in NFQUEUE and sends work queries through a bounded worker to the Core resolver. The intercepted original is dropped and replies are restricted to loopback. Personal UDP keeps its original path. Helper owns redirected TCP DNS from the initial SYN and classifies each message. DNS acknowledgement requires the queue, matcher digest, worker, TCP listeners, installed rules and Core target.

P1b provides schema 28 migrations from 26/27, a bounded local WireGuard import with explicit coverage, OS keystore storage, public-only backup and restore, and a work settings screen. Import only creates a disabled definition and local registration. Device enrollment on the peer is external. Lost credentials can be restored by attaching a matching file after turning protection off. The work screen reports the current generation and prerequisites and exposes explicit resume and off actions.

### Reproducible checks

Run `tool/rain_lab/strict_work/check_linux.sh <evidence-directory> --managed` on Linux and `tool/rain_lab/strict_work/check_windows.ps1 -OutputDirectory <evidence-directory>` on Windows. The runners record logs and source fingerprints. The Linux component lanes use disposable user, mount, network and PID namespaces. The managed lane needs passwordless sudo and a writable cgroup v2 hierarchy for one temporary cgroup. It uses private mount, network and PID namespaces and leaves the host installation alone. Serialize these commands with preparation or any other engine materialization.

The focused Go race suite covers the work operation/barrier, coordinator, Helper client/journal, startup recovery and private adapter guards. The real Linux runs also cover the concrete runtime with real TUN, private WG probes and an in-memory Helper; they separately cover TCP/UDP/DNS through private WG A/B, stale references and ownership through adapter wrappers; TCP/UDP through mips/system/gvisor/mixed across TUN rotation; actual nftables/NFQUEUE, loss of matcher or rules, journal restore, interrupted activation, missing TUN, explicit off and preservation of the user guard. Positive controls independently detect old-A, personal-exit, early-B and IPv4/IPv6 public-DNS leaks. The paired lane drops nine applied acknowledgements and reconciles each with GET. The managed lane uses the real Helper launch, authorization and IPC and a committed registration and intent. It interrupts Core after each of seven durable phases for activation, switching and deactivation, then verifies recovery before bootstrap, work DNS confinement with Core down, resume and explicit off. It also checks a same-UID fake Helper, missing Helper, Helper restart and corrupt or missing mandatory state.

After source changes run `dart tool/prepare.dart`, `flutter pub get`, `flutter analyze --no-fatal-infos`, and `dart run tool/test.dart --changed --summary-only`. Native checks and logs do not replace these repository checks. Do not manually edit generated `core/mihomo`; the engine changes are `rain-core/patches/rainclash/0081-outbound-config.patch` and `rainclash/0040-terminal-egress.patch`, materialized through the patch profile.

### Native acceptance matrix

Use a disposable Windows VM with administrator rights and a separate Linux peer/witness VM. The client needs a real personal TUN and an installed compatible Helper. Keep WG A and B, the personal proxy, public DNS and corporate DNS independently observable. Use only ephemeral lab keys and synthetic destinations. Record OS build, architecture, Core/Helper hashes, patch hashes, interface identity and the exact source revision including dirty files. Exercise each supported Windows architecture on its native runner.

| Scenario | Evidence required on both platforms |
| --- | --- |
| off to A, A to B, A to off | Stop after every phase; correlate generation, digest, independent address/DNS/disk ACKs and witness IDs. During closed admission no new U payload reaches A, B or personal. After open, B alone receives work traffic. |
| Operation races | Stop TCP before admission, during admission/revocation and before its first physical write; UDP before/after queueing and before the physical send; DNS before upstream, after response and before cache/client publication. Include retry, refresh and singleflight owners. |
| Lost response and replay | Drop every PUT response after application, reconcile GET, retry the same generation, reject stale/different-digest commands, and reject a same-generation private peer substitution. |
| Crash and restart | Kill only recorded lab PIDs between firewall, DNS and journal persistence and after every coordinator phase. Relaunch without Flutter through direct, autostart and Helper paths. Mandatory recovery never treats a missing Helper as an empty policy. An ordinary installation without the marker still starts normally. |
| Host readback | Windows: alter one WFP condition/action/interface and one effective NRPT namespace/resolver or install a conflicting more-specific rule. Linux: alter rules, queue binding or matcher. The corresponding ACK must become false. A durable journal alone never supplies a live-layer ACK. |
| DNS continuity | With Core unavailable, work names never appear at the public witness; drop/timeout/error are acceptable. Personal DNS works with a healthy Helper. Test UDP and TCP DNS, both IP families and suffix boundaries. |
| Legacy mutations | Old site-lock PUT/DELETE and uninstall cannot remove active work coverage. Confirm user keyword/regex status stays separate and user IP exceptions identify the incompatible binding. |
| Interrupted first enable and off | Restart after prepared/covering/covered with no previous A; repeat with a missing/replaced TUN. Explicit off needs no old WG key and removes only the work contribution after the approved final boundary. |
| Entry and exit bypasses | Check Global, Direct, SpecialProxy, INNER, delay tests, provider refresh/download, subscription paths, extensions and stale adapter references. No unauthorized internal request gains access to U. Peer failure returns an error while the work claim remains installed. |
| Witness qualification | Deliberately leak one unique ID through old A, personal, early B and public DNS and require all four detections. Delay a pre-T0 OS handoff until after T0 and require no false violation. An ingress write to Core does not establish the OS send time. |

Record actual results in the evidence directory. A missing row, skipped platform, unobserved physical send boundary or unexplained witness ID prevents acceptance. Do not infer a native verdict from compilation, unit tests, mock phase markers or absence of packets alone.

Canonical user documentation is under `docs/{en,ru,zh-CN}/site-lock/work.md`. Synchronize the website snapshot after the application documentation is committed, using the [website workflow](site-documentation.md).
