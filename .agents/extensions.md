# Protocol Extensions

Status: the Core runtime, catalog/describe seam, SDK, desktop installation, and desktop app surface are usable.
Signed production catalog installs stay disabled until the release public key is pinned; Android installation is still
unsupported. This file is the working roadmap. `project/_new/design/extensions/SPEC.md` and `PHASE1.md` are the
original design history, not the current checklist.

## Current Pieces

- `core/extensions/` owns the `extension` outbound, supervisor, egress SOCKS5 endpoint, local discovery,
  `getExtensions`, `describeExtensions`, and the signed desktop installer. Installation is serialized in Core; Dart
  only requests it.
- `../rainclash-extensions` owns the process contract SDK and the `openflux`, `qwdtt`, `naive`, and `olcrtc` wrappers.
  Its `manifest.json` and the shared `protocol.json` fixture are the wire contract; `release.sh` builds, archives,
  catalogs and signs releases.
- `<core home>/extensions/catalog.json` is the cached catalog of available entries; Core merges it with installed
  manifests for `getExtensions`. `catalog.json.sig` is verified against the key pinned in
  `core/extensions/catalog_key.go` before installation.
- `lib/subscriptions/imports/subscription/extension_catalog.dart` holds the runtime catalog cache and keeps the
  bundled snapshot as the offline fallback. Import asks Core to describe extension links when it is reachable.
- Installs from the signed catalog are marked verified; local developer archives are marked unverified. The
  desktop Extensions page refreshes the catalog, installs/updates/removes extensions, retries failed processes, and
  shows readiness, process count, version, license, maturity, and errors. Proxy cards and import review show missing
  or failed extension state with install/retry actions; the custom-proxy form edits `extension`, `link`, and `udp`.
- `pinnedCatalogKeyBase64` is still empty. Copy `catalog.pub` from the release output into
  `core/extensions/catalog_key.go` before shipping a build that enables signed installs.

## Invariants

- A missing, disabled, or incompatible extension must never make the profile fail to load. The node answers every dial
  with `extension <id> unavailable: <reason>`.
- Protocol traffic goes through the egress SOCKS5 endpoint. Core owns lifecycle and process state; Dart does not mirror
  it.
- Extension processes are trusted code. Never download or start an extension without verifying the signed catalog and
  the artifact hash; a hash stored in the same unsigned manifest is only corruption detection. `verified` means the
  extension came through the signed catalog; a local developer install is always unverified even when its manifest
  hash matches.
- The Go Core is pinned to the app. Extensions may have their own release cadence, but their contract must remain
  compatible with the Core protocol advertised in `CoreInfo.extensionProtocol`.

## Work Order

### 0. Correctness and lifecycle

- [x] Track UDP front connections with the same `active` lifecycle as TCP, so idle eviction cannot stop a live UDP
      association.
- [x] Carry `udp` from the catalog/`describe` result into the imported extension node. Today imported OpenFlux/qWDTT
      nodes default to TCP-only.
- [x] Add a supervisor test for UDP traffic staying alive past the idle timeout and for LRU eviction.
- [x] When the newest installed version is corrupt, fall back to the highest valid compatible version instead of
      selecting it before hash verification.
- [x] Fence `StopAll` with a closing state and wait for starts already in flight; do not let a start recreate the
      egress after shutdown.
- [x] Give a process that emits `fatal` but does not exit a bounded kill path.
- [x] Add concurrency/race coverage for start/stop, process death, and egress shutdown.

### 1. Capability and catalog seam

- [x] Extend the manifest/catalog entry with `name`, `schemes`, `udp`, `license`, `upstream`, `maturity`, and
      per-platform artifacts.
- [x] Wire the SDK's existing `describe` and `version` commands into Core. Use them for node names, server, UDP, and
      protocol compatibility; do not duplicate qWDTT/olcRTC name parsing in Dart.
- [x] Add a cached catalog API (installed and available) and make Dart import use it. Keep the bundled snapshot only as
      an offline fallback.
- [x] Return enough state from `getExtensions` for the UI: id, name, version, schemes, readiness, process count,
      verified state, and last error.
- [x] Add tests that prove a new catalog entry can be imported without changing Dart source.

### 2. Installation and trust

- [x] Define the install/update/remove API and one owner for desktop and Android. Do not duplicate download logic in
      the app and Core.
- [x] Verify the signed catalog with a pinned Ed25519 key; verify size, hash, and paths before extraction.
- [x] Install atomically into a versioned directory and keep the previous valid version for rollback.
- [x] Reject symlinks and non-local executable paths; enforce restrictive directory permissions.
- [x] Expose install, update, remove, and retry actions to Dart.
- [x] Mark local developer installs as unverified in the API and every UI surface.
- [x] Add a release pipeline for the extension repository: reproducible builds, manifests, checksums, signatures, and
      platform artifacts.

Android signed installation still requires the APK/native-library model in section 4; the desktop API is complete.

### 3. App surface

- [x] Add the Extensions settings page with installed/available/updating/error states.
- [x] Show an install action and a direct reason on proxy cards and import review for missing/incompatible extensions.
- [x] Add `extension` to the custom-proxy form only when its fields are supported; the YAML schema already knows the
      type.
- [x] Surface retry and per-extension process state through the Core RPC and the Extensions page.
- [x] Keep the existing protocol label fallback for unknown extension ids.

### 4. Platforms

- [ ] Windows: own the child tree with a Job Object using `KILL_ON_JOB_CLOSE`; plain process kill is insufficient.
- [ ] macOS: resolve whether the Core runs privileged with TUN. The current privileged-Core refusal makes extensions
      unavailable there; choose an unprivileged helper or an explicit unsupported state.
- [ ] Android: implement the APK/native-library discovery and signing model from the SPEC, or mark extensions
      unsupported on Android. The current home-directory lookup cannot execute an app-private binary under W^X.
- [ ] Verify stop and Core-loss behavior on each platform before advertising the feature.

### 5. Hardening

- [ ] Cap/stream extension stdout and status events so a noisy wrapper cannot grow Core memory.
- [ ] Add a bounded start-request write and ready timeout; a wrapper that never reads stdin must not stall a supervisor
      goroutine.
- [ ] Separate install errors from runtime crashes in the API and retry semantics.
- [ ] Update `SPEC.md`/`PHASE1.md` status and this file together when a phase lands.

## Acceptance For A User-Facing Release

- A fresh subscription with an extension link imports a node, offers the install action, installs a signed artifact,
  and passes a delay test with TUN on and off.
- The same profile still loads with the extension absent; its other nodes work.
- A failed/corrupt update leaves the previous valid extension running.
- UDP and TCP both work for wrappers that advertise UDP.
- Windows, macOS, and Android either have a tested path or an explicit unsupported state in the UI.
- No extension can be installed from an unsigned source without clearly visible unverified status.
