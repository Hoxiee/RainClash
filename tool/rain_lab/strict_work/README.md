# Strict work traffic witnesses

These checks exercise components. They do not approve a release. The remaining integration work and the native acceptance matrix are recorded in [the implementation handoff](../../../.agents/strict-work.md#implementation-status-and-resumption).

## Repeat the Linux checks

```sh
tool/rain_lab/strict_work/check_linux.sh /tmp/rainclash-work-evidence --managed
```

The runner materializes the engine, runs the Go packages and race checks, checks the Helper, then runs the real private WireGuard transport, all four TUN stacks and nftables/NFQUEUE recovery tests. It needs a C compiler for the Go race detector. Each native test gets a separate isolated lab. Logs and source fingerprints are retained in the requested directory; ephemeral peer keys and test binaries are removed. `result.json` distinguishes completed component checks from P1a acceptance. A failed run leaves it incomplete.

`--managed` requires passwordless sudo and a writable cgroup v2 hierarchy for a temporary cgroup. The lab runs the built Helper and its own Core in private mount, network and PID namespaces. It stops Core after each durable journal phase on activation, switching and deactivation, then verifies recovery, resume, off and DNS confinement with Core down. It also checks Helper restart, a fake local Helper and missing or damaged protected state. Run it separately from `dart tool/prepare.dart` and other engine materialization commands.

The UDP TUN probe retries a datagram on timeout. A physical TUN read started in a retired generation can be dropped across rotation; UDP does not guarantee delivery. The separate stale-generation assertion requires the old view's write to fail without writing any bytes, and the interface identity must remain unchanged.

## Prepare a Windows checkout

Transfer the complete working tree, including the modified `rain-core` submodule and its new patch files. A parent repository diff does not contain untracked files or the submodule's dirty contents. Materialize `core/mihomo` from those sources; do not transfer it as authoritative source. Use the repository's Go, Rust, Dart and Flutter toolchains, plus the Windows native build dependencies in `.agents/project.md`.

From a PowerShell terminal at the repository root:

```powershell
./tool/rain_lab/strict_work/check_windows.ps1 -OutputDirectory "$env:TEMP/rainclash-work-evidence"
```

This runs native Go and Rust component tests, builds the desktop Core and Helper, and records their SHA256 hashes. It does not install a service, start RainClash, change WFP/NRPT, or perform native acceptance. It requires neither elevation nor changes to an existing installation. Run native enforcement tests later in a disposable Windows VM with administrator rights and independent traffic witnesses, following the handoff. A Linux cross-build cannot substitute for that run.

## Qualify the witnesses alone

From the repository root, run the Linux transport controls with:

```sh
tool/rain_lab/strict_work/linux.sh > /tmp/strict-work-controls.jsonl
```

Requires Bash, Python 3.9+, iproute2, util-linux, wireguard-tools, kernel WireGuard and unprivileged user/network namespaces. The runner creates a private client namespace and three peer namespaces. It runs an optional command after the controls in the same client namespace, with the temporary witness directory in `STRICT_WORK_LAB`. Leaving the PID namespace stops its processes and the runner removes the ephemeral keys.

A and B each serve the same TCP and UDP origin at 198.18.0.1:18080 and TCP/UDP DNS at 198.18.0.1:53 behind a distinct WireGuard peer. The personal namespace serves an HTTP CONNECT proxy at 192.0.2.14:3128 to a third copy of that origin and a TCP/UDP public-upstream witness at 192.0.2.14:53, 2001:db8:3::2:53 and fe80::53%eth0:53. Every service is isolated from the host network.

Each probe carries a random 128-bit ID in its payload or DNS question. The client records the interval around its socket send. The receivers record their own identity, protocol and observed ID before replying. Both sides share the kernel's monotonic clock. Comparing receipts to the local send interval distinguishes a write on an old session after closure from a delayed delivery before which the sender already returned. A send overlapping a phase boundary requires finer instrumentation and fails the classifier.

The controls deliberately deliver through old A, personal TCP, public DNS and early B while the simulated barrier is closed. They also suspend the A receiver around a pre-cutoff send and read it after the cutoff. Success requires each submitted ID exactly once and exactly those five violations (the public-DNS controls cover both IP families). These controls qualify the observers for later Core/Helper testing. For integrated acceptance, record the actual Core-to-OS handoff and persisted T0. An application write to Core's listener is only an ingress event.

The Linux runner also runs `TestWorkRuntimeNativeLab`. The real Core coordinator rotates a TUN stack, rebuilds the active profile, DNS and controller, and sends work probes and TUN traffic through WG A then B before returning to the personal proxy. Its phase host is an in-memory fixture. The managed lane checks registration, durable intent and authorization through the real Helper.

The paired `work_runtime_kernel_pair` lane runs that Core against the real Helper phase implementation and kernel rules through an isolated HTTP harness. `capabilities.py` requires the private user namespace, drops all capabilities except NET_ADMIN/RAW and sets NoNewPrivileges before executing Helper. The lane drops nine applied phase acknowledgements, checks reconciliation through GET, probes denied work DNS and usable personal DNS during closed phases, and exercises TCP/UDP across IPv4, IPv6 and link-local with both ordinary and interface-bound clients. Each connection alternates personal/work/personal queries. The managed lane separately verifies the production authorization and recovery path.
