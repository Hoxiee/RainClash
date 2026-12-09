# Strict work checkpoint — 2026-12-09

The maintainer stopped implementation, then explicitly resumed it with “Гоу, че там делали”. All changes remain in the working tree, including untracked files and the dirty `rain-core` submodule. No commit, push, release, website publication or host application launch was performed. Resume from this checkout rather than resetting or reimplementing it.

Read [strict-work.md](strict-work.md) for the fixed safety contract, P1a implementation details and native acceptance matrix. This checkpoint records the newer P1b work and the exact verification boundary.

## Current verification — 2026-12-09

The current request is to finish the Linux and platform-independent work before the separate native Windows session. The source checkout is `fix/core-audit-evidence`. Preserve its tracked and untracked changes and the exact `rain-core` revision. The engine's work patches 0024/0025 are tracked in `rain-core`; inspect its status for other local changes. Do not transfer a materialized `core/mihomo` as source.

- The speed test captures its transport generation before scheduling work. Direct requests classify names before system DNS and check every returned address before TCP/QUIC can connect. A stale test cannot perform a fresh lookup or redial through the next generation. The focused Go speed tests passed.
- Restore validates public work definitions off the UI isolate. Empty definition lists skip that work. Restore captures the current settings before its asynchronous transaction, which preserves the existing WebDAV account and app selection when the backup omits them.
- Linux uses a dedicated native Secret Service channel. The upstream Flutter Linux plugin unwound through the Flutter engine and aborted when the session bus was absent on this host. The new channel calls libsecret directly on a worker, rejects locked collections/items and returns a redacted error. An isolated GTK/Flutter build with production adapter sources passed store/read/delete, a locked default collection and a nonexistent session bus. See `/tmp/rain-work-keyring-locked.log`. Windows retains the DPAPI backend.
- `/tmp/rain-work-verified-flutter.log` records 135 focused tests passing. The work group measured 386/395 lines, 97.72%. Prepare and pub get passed. Analyzer reports the pre-existing `egg.dart:89` informational diagnostic. UI preview PNGs are in `.dart_tool/preview/out/rain_work_networks_preview_*.png`.
- Go Windows amd64 and arm64 Core cross-builds passed. Rust Helper checked both MSVC targets with `windows-service`; logs are `/tmp/rain-work-final-win-{go,rust}-*.log`. The Windows component runner embeds the SHA256 of its own built Core. Full SCM, WFP, NRPT, startup modes and DPAPI still need native Windows. Follow the [acceptance matrix](strict-work.md#native-acceptance-matrix) and [runner instructions](../tool/rain_lab/strict_work/README.md).
- Canonical docs compile through the site's Markdown engine in all three languages. The website snapshot check correctly reports the new pages missing from its current source inventory. Snapshot refresh requires an authorized application commit per the website workflow.
- Linux Go suites and focused race passed. Helper reported 204 passed and two native lanes excluded from the unit run. Both native Helper lanes passed, along with WireGuard, four TUN stacks, positive witness controls and concrete runtime. See `/tmp/rain-work-linux-verified-evidence`. The paired lane passed all nine applied ACK losses after the positive personal UDP probe was given three seconds and a witness diagnostic.
- On the same Core and Helper binaries, the standalone managed rerun passed all 21 phase interruptions, fake and missing Helper, Helper restart and damaged or missing protected recovery state. See `/tmp/rain-work-managed-verified-unique.log`. The previous combined run passed all 21 phases, then failed on a lab-only socket collision in host /tmp. The lab now binds randomized 32-bit socket names and retries existing names. The old combined `result.json` correctly remains incomplete.
- Network evidence pins `rain-core` `f4204b746b207a8bc2ff188ad1f7f4e6c4711752` and the 140-patch profile. Separate engine edits appeared in the live submodule during verification. They are outside this evidence and were preserved. The full Linux build in the shared checkout encountered concurrent engine patch materialization. A fully isolated application checkout with the same P1 source changes and the pinned clean submodule is at `/tmp/rain-work-build-vyg7857w/app`. The isolated checkout built the complete Linux debug bundle with Safe Mode defined. See `/tmp/rain-work-isolated-app-build.log`. The final work screen and circular loading lint passed five tests on that same snapshot. The final combined runner writes `/tmp/rain-work-build-vyg7857w/linux-evidence`.

## Windows handoff

1. Transfer the tracked and untracked application changes with the pinned engine revision. If newer engine patches are part of the target build, rerun the Linux and Windows checks on that composition. Run `tool/rain_lab/strict_work/check_windows.ps1` on each supported native architecture.
2. Use a disposable administrator VM and the independent WireGuard A/B, personal and DNS witnesses in the [native acceptance matrix](strict-work.md#native-acceptance-matrix). Exercise actual SCM startup and restarts, including direct launch and autostart, and inspect effective WFP and NRPT policy after each phase. Record the OS build and exact binary and source fingerprints.
3. Exercise the P1b UI with a fresh Windows user and ephemeral WireGuard credentials. Import with TUN disabled, verify activation only after TUN and Helper are ready, restart, and resume the same generation. Verify DPAPI roundtrip and key removal, unavailable credentials, public-only backup and matching-file reattachment after restore. Verify a missing key does not prevent explicit off.
4. Record the native verdict before release. Refresh the website snapshot from the authorized application source revision once that revision is committed.

## Earlier continuation — 2026-12-09 (historical)

The maintainer explicitly requests **all remaining work before native Windows acceptance**, not another partial handoff. No commit/push/release or host service replacement is authorized. Keep working. The latest AGENTS.md additions concern maintenance branches; preserve the unrelated maintenance/Android/RCX/dependency changes that appeared during this task. No subagents were spawned.

Implemented since the older checkpoint:

- Production `workPolicyPrepare`, `workPolicySubmit`, status RPCs in `core/work_commands.go`; actual authenticated HostClient is configured on every native launch. Prepare uses authoritative Helper A/U, resolves/pins endpoints, checks actual TUN, current effective locks and read-only Helper preflight for union/final limits. Submit requires the cached public prepared snapshot and immutable registration/transport binding. Flutter commits and rereads the DAO intent before authenticated submit. Pending intent generation is included in every prepare to avoid reusing an uncommitted generation. Secret RPC arguments bypass Dart generic argument logging and native raw argument frames are erased after decoding. Native snapshots validate keys, device identity, MTU/keepalive/families and bounds.
- Public peer binding now includes a hash of the network/device public registration snapshots. Secret references are immutable; a lost-key reattachment creates a fresh reference/device registration only after explicit off. Existing identical credentials are a no-op; replacing existing credentials is rejected. Deletion holds the DB transaction while checking intent and deleting keys.
- Safe default WorkExit DNS probe (SOA suffix or PTR covered address) travels through the same controlled WG exit; personal profile probes cannot authorize it. Explicit HTTP probes remain supported.
- Recovery permits normal bootstrap only after installing the authoritative U barrier before IPC; extensions are paused. A replaced/recreated personal TUN while closed recovery can establish a fresh generation. Windows still uses its protected Program Files marker/journal and SCM peer authentication.
- **Linux journal hardening**: former same-UID StateDirectory was removable by the GUI. Root installer now preserves `/var/lib/rainclash-helper/<uid>/recovery-state`, root:root0644 with root-protected ancestors. systemd253+ `OpenFile=...:work-state` delegates a single O_RDWR inode FD to the non-root Helper (still only NET_ADMIN/RAW). Two checksummed 2MiB slots preserve known incomplete writes; corrupt committed state fails closed rather than falling back to off. File is never reset on upgrade, missing mandatory storage blocks startup/uninstall. Helper sets DUMPABLE0, validates inode/access, sets CLOEXEC, and stores its PID/starttime public writer identity before listening. Core authenticates SO_PEERCRED against that root state plus live starttime/caps; a same-UID fake socket cannot authorize recovery. No extra capability/root broker/UID switch was added.
- New Rust `service/work_store.rs`, Go `cmd/core/work_store_linux.go`, root storage reader/corruption tests, and native RPC snapshot/decoder tests. Last Rust run before the newest metadata check:204 passed2ignored; Go new native API/reader tests passed `/tmp/rain-work-native-api-tests.log`. Full checks still need rerun on final sources.
- New Dart `lib/work/session.dart`, providers and `lib/views/work_networks.dart` expose Windows/Linux Advanced entry, bounded local WG file import, explicit coverage, activate/resume/off, reattachment/deletion, prerequisites and Safe Mode. Reports correlate generation and independent ACKs, reject malformed status, fence stale refresh/restart replies. Import/restore validation use top-level `compute` callbacks: an actual second-import test exposed an Isolate.run closure capturing an opened FFI Database; fixed.
- Localization fragment work.networks in all10locales and canonical work docs in en/ru/zh-CN plus manifest entry. Connecting label now says connection unconfirmed. Website snapshots remain untouched because no source commit is authorized, per `.agents/site-documentation.md`.
- Flutter focused work+DB+migration run passed86 tests; after reattachment and widget additions `flutter test test/work test/views/work_networks_test.dart` passed40 tests (`/tmp/rain-work-ui-tests.log`). Current analyzer has no new type errors; prior output had old egg.dart info and a test brace info which is now fixed. Full changed tests/coverage/final analyze remain pending.

Linux managed acceptance harness:

- `tool/rain_lab/strict_work/linux.sh` has opt-in STRICT_WORK_MANAGED root mode, private mount/net/PID namespaces and private /run,/var/lib, plus one unique temporary host cgroup. Never installs/replaces host service. Ordinary component mode retains user namespace.
- `managed.py` runs actual production root-owned hash bundle Helper -> Core launch with same UID/caps/cgroup as the installed service, real Core IPC/RPC and SQLite precommit. It proves writer permissions and FD non-inheritance, unmanaged mutation rejection, real A/B/off WG DNS/TCP/UDP paths and readiness. User-mode HTTP proxy has no UDP; after off the personal TCP/DNS controls apply. Work UDP retries a retired TUN read as documented.
- Test-only `persist_pause.c` LD_PRELOAD fsync shim pauses the real Helper after a committed public phase. No production pause API. Root watcher checks closed traffic before killing Core at armed/committing/final, then checks work DNS denial/personal DNS continuity with Core dead, and relaunches actual Core. All7 phases of activate/switch/disable have passed with real TCP/UDP/DNS and later-receipt checks on `/tmp/rain-work-managed-matrix.log` BEFORE the newest Helper-restart/fake-peer additions. The current rerun tests those additions too; check its actual result. A fixture bug after the last off/open restart (no TUN bootstrap before another activation) was corrected; not a production bug.
- `check_linux.sh <output> --managed` now builds a Core-pinned release Helper and shim and includes this native managed lane. Must run the entire runner against frozen final sources; older Linux evidence fingerprints are stale. result.json still p1aAccepted:false because Windows deferred.
- Temporary current binaries: `/tmp/rain-work-managed-Core`, `services/helper/target/release/helper` (pinned to that earlier Core). They predate the newest validation tests/dependency WIP. Final official runner rebuilds exact sources.

## Maintainer decisions

- P1b preparation is authorized now; native Windows testing happens later with another agent. Windows acceptance remains a release gate. Do not describe the feature as production ready.
- The maintainer delegated the import and registration design. There is no supplied corporate provisioning API. The chosen initial format is a local standard WireGuard configuration plus a separate work coverage policy.
- Import leaves the work network disabled. A locally stored device public key proves the configuration/key association, not remote enrollment or peer reachability. Only a probe through the current generation's private WG exit can establish readiness.
- Keys belong in the OS keystore. The application DB stores public configuration, registration references and desired transition. The protected Helper journal remains the sole recovery authority for A/B coverage, generation, phase and digest.
- A running personal TUN and compatible Helper remain prerequisites. Import must work without enabling TUN. No automatic first-activation TUN bootstrap.
- The stop request was revoked by the latest explicit resume. Continue the authorized work; no additional format/registration question is needed.

## Latest resumed work (supersedes the old verification boundary below)

- Backup/restore now has actual archive, source-immutability and provider integration tests. A separately copied SQLite snapshot strips device registrations and intent with secure-delete plus VACUUM. Reading an untrusted archive returns public definitions only. Restore preserves local registration/intent even under the override strategy and skips identical public definitions on repeated restore.
- Work network reads now fail on malformed rows instead of using the tolerant common reader that silently skips/logs unreadable rows. Malformed work JSON/config rejects backup with a redacted BackupException. Network names are bounded to 256 characters.
- Restore deduplication uses a hash set instead of scanning the existing list for every item. Validation still runs in the caller of restoreDefinitions; inspect its worst-case UI-isolate cost before exposing the final UI.
- A new keystore reference is deleted on write/readback failure when the backend permits cleanup. Existing references are preserved. Readback corruption, write-then-error and locked-readback test cases pass; the redundant fake channel setup was removed. Actual native keyring/DPAPI behavior remains unproved. Cleanup cannot guarantee deletion while the backend itself refuses deletion.
- Device public-key derivation matches RFC 7748 Alice's X25519 vector. A configured HTTP probe must be inside work coverage, without credentials, query or fragment, with a valid status/port. Empty probe URLs remain permitted for disabled imports; activation still needs a deliberate HTTP endpoint or a future safe work-DNS probe.
- Endpoint errors are normalized/redacted, including invalid ports; canonical DNS names prevent a trailing-dot/case variant from bypassing the endpoint/work-suffix exclusion. Work CIDR address families need matching local WG addresses.
- Native work Peer now retains MTU and PersistentKeepalive and validates their limits. The real concrete-runtime Linux lab exercises MTU 1380 / keepalive 1.
- Fixed a durable replay gap: an enabled Transition now requires peerDigest, the hash of versioned PUBLIC device/server identities and WG transport configuration. Private/PSK values or fingerprints are excluded. Helper persists and hashes that opaque binding. Core recomputes it on every switch; substitution with either the old or a freshly recomputed binding cannot reuse a recovered generation. An unchanged peer can resume. Off carries no binding and still needs no old keys.
- Shared Go/Rust journal fixtures were updated; missing or malformed bindings fail closed. Dart WorkTransition carries peerDigest and prepareIntent checks its canonical form. Models must be regenerated through prepare, never edited in generated output.
- DesktopWorkAuthority.SaveWorkIntent and Runtime.SaveIntent were renamed to RequireCommittedIntent. The production boundary is precommit in Flutter, then authenticated immutable submit. Core verifies the submitted snapshot; IPC alone is not independent proof of a SQLite commit. No production authority or work RPC is installed yet, and the recovery RPC gate remains closed.
- The senior skill consultation returned REFRAME from one available reviewer; the second configured reviewer was unavailable. The response was adopted, not treated as panel consensus. Brief/log: /tmp/rain-work-authority-brief.md and /tmp/rain-work-authority-senior.log.
- Fork storage/core contracts now cover these invariants, new paths are classified, and the measured work coverage group has a 95% floor.

Verified resumed runs:

- An intermediate focused Flutter run passed 151 tests, before the newest probe and peer-binding DTO additions. Log: /tmp/rain-work-p1b-resume-tests.log.
- Intermediate analyze passed with one pre-existing info in lib/views/dashboard/simple/egg.dart:89. Log: /tmp/rain-work-p1b-resume-analyze.log.
- Full official Linux runner PASSED with the new binding/transport options: /tmp/rain-work-linux-resume-evidence, log /tmp/rain-work-linux-resume-runner.log. CGO-free Go packages, focused race, Rust 203 passed / 2 ignored, real WG/TUN/runtime/Helper and paired lanes, release binaries and exact source fingerprints. result.json still explicitly says p1aAccepted:false.
- Final changed Flutter run selected 587 files: **8275 passed, 1 failed** after per-file reruns. The remaining failure is pre-existing and outside this task: test/providers/config_test.dart:194 expects const PatchClashConfig (findProcessMode strict), but HEAD's config provider intentionally uses defaultFindProcessMode, which is always on Linux/Windows. Both relevant sources are unchanged in this work; do not claim the entire suite is green or silently change the unrelated test. Three other shared-isolate files passed their isolated reruns, including the SQLite CLI test (its initial temporary native-asset error was unrelated to schema 28). Log: /tmp/rain-work-p1b-resume-changed-tests.log.
- Final analyzer passed (one old egg.dart:89 info): /tmp/rain-work-p1b-resume-final-analyze.log. Final focused work/database run passed 32 tests: /tmp/rain-work-p1b-resume-final-focused.log. Its work coverage was 216/220 lines (98.18%), above the new 95% floor. A subsequent test-only platform annotation scopes the system-keystore file to Windows/Linux; its fresh isolated run passed all 7 tests (/tmp/rain-work-p1b-resume-platform-test.log).
- Windows Go cross-builds (with_gvisor) for amd64 and arm64 passed; Rust x86_64-pc-windows-msvc windows-service check passed with its old reap_exited_core dead-code warning. Logs: /tmp/rain-work-resume-windows-{amd64,arm64,rust}.log. These are compile checks, not native WFP/NRPT/SCM/DPAPI acceptance.
- Preparation/materialization was serialized; independent cross-compilation checks ran in parallel. The local wg executable is not in the default PATH; use PATH=/tmp/rain-wg-tools.pkEzdTJo/usr/bin:$PATH for the Linux runner. Do not install/replace a host Helper for these isolated checks.

- Final Go vet for workpolicy/cmd/core/root (CGO-free, with_gvisor) and fork registry check passed: /tmp/rain-work-resume-vet.log and /tmp/rain-work-p1b-resume-fork-check.log. git diff --check and Linux evidence source-fingerprint verification were clean. No owned build/test process remained running at the handoff. No commit/push or website changes occurred. Public UI/docs are still pending with the unfinished feature; no public work entry was exposed.

The next major implementation is concrete precommit/submit authority and native activation/resume/off RPC, followed by managed startup/recovery consumer acceptance and the UI/localization/public docs. The journal binding now covers the actual resolved peer endpoint; a prepared/resumed plan must use the same bound public transport parameters or start a new generation. Immutable keystore registration references must also bind PSK provenance without putting a secret fingerprint into the public journal.

## P1b files now written

### Public model and schema 28

- `lib/models/work_network.dart`: Freezed public DTOs `WorkCoverage`, `WorkNetworkConfig`, `WorkNetwork`, `WorkDeviceRegistration`, `WorkTransition`, `WorkIntent`; exported by `lib/models/models.dart`.
- `lib/database/work_networks.dart`: work networks, immutable device registrations, singleton desired intent and `WorkNetworksDao`.
- `lib/database/database.dart`: schema 28, the three new tables and DAO. The existing unshipped validation-error column addition is folded into the `<28` migration. Every new table/column creation checks existing shape, supporting 26, 27 and partial development upgrades.
- `lib/database/converter.dart`: JSON converters for public configuration and intent.
- Network revision validation and writes share a DB transaction. Registration IDs are immutable; `(networkId, publicKey)` and `secretRef` are unique. Pending intent has foreign keys protecting its network/device references. Off intent carries no device reference and needs no old private key.
- Desired intent rejects stale generations, a different snapshot for the same generation, and network/device/revision/coverage mismatches. The singleton table uses `CHECK (id = 1)`; its insert ID is `Value(1)`.
- `test/database/migration_v1_to_v2_test.dart`: current-version assertions updated to 28; dedicated 26/27 and partial-work-table migration cases added. Deliberate `backUpBeforeUpgrade(..., 27)` examples remain unchanged.
- `test/database/work_networks_test.dart`: nested JSON roundtrip, idempotent/stale intent, invalid associations, immutable registration, FK protection, concurrent revision changes, off without keys.

### Keystore, parser and repository

- `pubspec.yaml` / lock: `flutter_secure_storage ^11.2.0`, direct `uuid ^4.5.3` (already a resolved transitive dependency).
- `lib/work/credentials.dart`: opaque/redacted `WorkCredentials`, X25519 public key derivation, `WorkKeyStore` seam and `SystemWorkKeyStore`. The system adapter checks reference format, writes only new references, verifies readback, verifies deletion, redacts backend errors and has no plaintext/file fallback. Windows/Linux only.
- Windows backend is the plugin's modern DPAPI implementation; Linux uses libsecret/Secret Service. Linux build/packaging already had libsecret dependencies. Actual locked/unavailable native keyring and Windows DPAPI behavior still need platform tests.
- The generated desktop plugin registrants changed automatically during dependency resolution (Linux, Windows and macOS). They were not hand edited. Do not discard these as unrelated output; verify repository tracking conventions before eventual commit.
- `lib/work/validation.dart`: typed redacted input errors; canonical 32-byte base64 key validation; IPv4/IPv6/CIDR validation; no scoped or IPv4-mapped IPv6 addresses; normalized CIDR union; ASCII/punycode DNS suffix validation; endpoint, resolver, local address families, allowed IP coverage, MTU and keepalive validation.
- `lib/work/import.dart`: bounded 64 KiB local WG parser, exactly one Interface and one Peer, supported fields retained; unsupported directives and repeated scalar fields fail with the field name. Repeated Address/DNS/AllowedIPs accumulate. No script hooks are executed.
- Supported fields: Interface PrivateKey, Address, DNS, MTU; Peer PublicKey, PresharedKey, Endpoint, AllowedIPs, PersistentKeepalive.
- Exactly one explicit DNS IP is supported, with optional DNS search suffixes. AllowedIPs must cover the work resolver and work CIDRs. At most one local address per IP family. Numeric endpoint cannot belong to work CIDRs; domain endpoint cannot belong to a work suffix. Native preparation must also validate every resolved endpoint against U.
- Default inferred work coverage uses non-default AllowedIPs and DNS suffixes. A full-tunnel configuration with no suffix requires explicit work coverage. A `/0` must not silently claim the whole internet as work coverage.
- `lib/work/repository.dart`: parse and public-key derivation in an isolate; save new key first; transactionally save public network plus local registration; DB failure removes the newly written key. Import never creates activation intent or invokes Core. Reading a key verifies its derived public key matches registration; missing keys return null.
- `test/work/fixture.dart`, `import_test.dart`, `credentials_test.dart`, `repository_test.dart` cover parsing, redaction, policy validation, full-tunnel coverage, adjacent allowed CIDRs, keystore errors, transaction rollback, no activation and mismatched restored key identity.

### Backup/restore — original stop checkpoint (verification superseded above)

The final edits before the stop request are this unfinished integration:

- `lib/models/state.dart`: adds `MigrationData.workNetworks` and imports the public work model.
- `lib/common/backup.dart`: writes the archive from a separate temporary copy of the provided DB snapshot. That copy deletes `work_intents` and `work_device_registrations` with secure-delete plus VACUUM; the supplied snapshot/active DB is not edited. Only public network definitions remain. Reading backup returns validated public work definitions, never restores activation intent/registrations.
- `WorkNetworkRepository.restoreDefinitions`: transactionally merges public definitions under fresh UUIDs/revision 1, skips existing identical name/config pairs and preserves current local networks/registrations/intent.
- `lib/providers/action.dart` imports the repository. `lib/providers/actions/backup.dart` merges work definitions during restore except `onlyProfiles`.
- No backup tests were added/run for these edits yet. Generated `MigrationData` is now stale: run prepare before analyzing/testing. Do not mistake stale generated getter errors for a design verdict.
- The selected backup behavior requires reimport/reattachment of credentials for restored definitions. That interaction and its UI text are not implemented. No secret export format was designed.

## Verification boundary

### Confirmed before the last backup edits

`flutter test -r failures-only test/work test/database/work_networks_test.dart test/database/migration_v1_to_v2_test.dart` passed **63 tests**.

Log: `/tmp/rain-work-p1b-tests.log`.

Successful preparation log: `/tmp/rain-work-p1b-storage-prepare.log`. Dependency resolution log: `/tmp/rain-work-p1b-dependencies.log`; explicit pub-get log `/tmp/rain-work-p1b-pub.log`.

An earlier analyze run failed on the new singleton ID, recursive getter warning, missing direct UUID dependency, braces and AppleOptions override signatures. Those reported new-code issues were fixed before the 63 green tests. **Analyze has not been rerun after the fixes.** `/tmp/rain-work-p1b-analyze.log` is the old failed result. It also reports an unrelated existing info in `lib/views/dashboard/simple/egg.dart`.

`git diff --check` was clean at the stop checkpoint. No prepare, analyzer or test was launched after the stop request. No owned implementation/test process was still running at the checkpoint.

### Earlier P1a Linux evidence

The full official Linux runner passed before the P1b changes:

- Evidence: `/tmp/rain-work-linux-evidence/`.
- Runner log: `/tmp/rain-work-linux-runner.log`.
- `result.json`: `componentChecks: passed`, **`p1aAccepted: false`**.
- Full CGO-free root Go suites; focused work race suites; Rust 202 passed, 2 ignored; actual WG/TUN/runtime/Helper kernel and paired lanes; production Core and release Helper builds; exact source and binary fingerprints.
- The paired lane includes nine interrupted concrete-runtime phases and nine dropped applied Helper acknowledgements over A/B/off, reconciled by GET. Its HTTP harness deliberately bypasses real managed-process authorization and is not proof of the normal production entry path.
- Evidence fingerprints describe the sources at that run. P1b/model/doc edits occurred later; do not claim those old fingerprints describe this entire current tree.
- Windows Go amd64/arm64 builds and Rust Windows cross-check passed earlier. They are not native WFP/NRPT/SCM/DPAPI acceptance.

## Unfinished production integration

- No production work activation/resume/off RPC is wired yet. No concrete application-to-native registration/intent authority exists yet. `core/work_runtime.go` intentionally requires a non-null `DesktopWorkAuthority`; do not replace it with a noop.
- Recovery remains closed to traffic-capable RPCs in `core/work_recovery.go`. The normal entry path must be proved before widening that gate. Every native launch still checks the Helper marker/journal before IPC/listeners.
- The concrete Core owner, barrier, Helper phase protocol, private WG and HTTP probe exist, but the Dart P1b layer is not connected to them.
- MTU and keepalive now reach the native private WG option and real Linux runtime lab. Production RPC DTO assembly must preserve those fields too.
- Import currently permits an empty probe URL. Existing native runtime requires an explicit HTTP probe within B. A safe work-DNS probe or explicit imported/configured work HTTP probe is still needed. Personal profile test URL must never fill this role.
- No work UI, providers, localized strings or preview was implemented. UI/localization skills were read, not completed. No public docs/site content was changed. Work code has no public UI entry point yet.
- P1a's outstanding consumer audit, native managed startup, crash/restart phase matrix, lock/Helper revision correspondence, status/peer failure and native Windows acceptance remain documented in `strict-work.md`.

## Resume details and known review items

Read the latest resumed-work section first, then the current diffs and check results. The original stop checkpoint below is historical; its unverified backup status and old authority method name have been superseded. Finish the native authority/RPC composition before exposing activation in the UI. Required final repository checks remain pub get, analyze and changed test selection; no completion claim before they pass.

Review these implementation details while completing P1b:

- Keystore unit tests use injected storage failures and are scoped to Windows/Linux. They do not prove the real native backend.
- X25519, readback corruption and backup/source/restore tests are now present and green. Credential reattachment and real native keyring failure/restart coverage remain unfinished.
- New-reference write/readback failures now attempt bounded cleanup without deleting pre-existing references. If the backend refuses deletion, an inaccessible protected orphan can remain; no plaintext fallback or activation is created.
- Configured probes, endpoint errors and work/local address-family consistency are validated. An empty imported probe still needs an explicit activation-time policy (configured work HTTP URL or a safe native work-DNS probe).
- Imported unsupported fields must remain explicit failures. Current format accepts ASCII/punycode DNS suffixes, not arbitrary Unicode; document or extend deliberately.
- Fork storage/core contracts and work-storage check/classification were updated. Preserve these when wiring the production RPC.
- Public behavior documentation belongs in canonical application docs. Website snapshot synchronization awaits explicit source-commit authority; do not invent a source revision or commit to satisfy the snapshot tool.

### Engine patch/source discipline

Never edit generated `core/mihomo` or pristine upstream by hand. Authored changes are in `rain-core/patches/rainclash/0081-outbound-config.patch` and `rainclash/0040-terminal-egress.patch`, listed in `rain-core/profiles/rainclash.txt`.

Existing scratch paths:

- `/tmp/rain-work-engine-h00jfh3v/tree` — editable engine scratch.
- `/tmp/rain-work-engine-h00jfh3v/base` — partial original-file baseline.
- `/tmp/rain-work-engine-h00jfh3v/pack.py` — repacks 0025; copy its resulting patch into rain-core.
- `/tmp/rain-work-frozen-engine` and `/tmp/rain-work-frozen.mod` — frozen engine and alternate root module file.

Before editing a previously untouched existing engine file, save its original into the baseline; otherwise the pack script can omit it. `component/egress/domain.go` is a new file: it must have no baseline copy. The numerical remote-DNS pin in `adapter/adapter.go` is now included in 0025. An earlier full runner caught that packaging omission; it was fixed and all materialized `.go` files matched the frozen engine before the successful run.

Do not run materializers concurrently: `dart tool/prepare.dart`, `dart tool/mihomo.dart apply`, official lab runners and build hooks can all materialize the same tree. A previous parallel prepare/runner run failed on Git locks and patch conflicts; sequential reruns succeeded. Preserve other agents' processes and changes.

### Other people's WIP

Do not absorb, reset or clean these unrelated changes:

- `.agents/architecture.md`.
- Android Core Gradle/manifest/AIDL/CoreBridge/CoreService/resource changes.
- `core/rcx/advanced_test.go`, builtin bypass CN/IR/RU YAML and whitelist RU/scenario YAML.

The sibling website was clean at the checkpoint. Do not change its branch or publish anything. All application/submodule work remains uncommitted; no commit or push permission was given.
