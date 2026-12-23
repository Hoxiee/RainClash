# Changelog

<!-- Generated from release_notes/ by `dart run tool/changelog.dart changelog`. Edit the notes, not this file. -->

## v0.1.4

Traffic usage history, outbound IP quality, refreshed logs and a hardened Core.

### New

- **Traffic usage**: a traffic page and dashboard widget show usage by app, domain and node for day, week and month; data stays on the device.
- **Outbound IP quality**: the IP sheet shows a purity score with source breakdown and nested lookup-service settings.
- **Logs**: filter by level, pick the level from the menu and open a mobile detail/copy sheet.
- **Interface**: pull-to-refresh on profiles and proxies, a Memory info widget on the simple dashboard, contributor links on About, and clear DNS/close-all actions in Requests.

### Improved

- **Core**: rain-core 1.19.35-rain.2 hardens Finalmask, Vision and MASQUE validation, keeps full relay buffers for framed protocols such as VMess, and updates to x/net 0.64.
- **UI**: prism 0.2 list headers, info headers, fills and segmented controls; app bar actions share the bar fill.
- **Defaults**: process lookup defaults to strict and to always on Windows and Linux; fresh installs enable the unified delay override.

### Fixed

- **Region rules**: changing the region replaces the previous region's direct rules and clears them when direct routes are off; region copy no longer claims DNS changes.
- **Diagnostics**: the internet check accepts any HTTP response and waits for slow servers, and routed and direct service checks run without cancelling each other.
- **System proxy and DNS**: proxy failures show a localized reason, and omitted DNS nameservers keep the Core defaults.
- **Dashboard**: the verified check lasts four visible seconds, pauses off screen and survives the power-button egg; the Core status button keeps its round glass.

## v0.1.3

### New

- **DNS overrides**: a Fake-IP Disable Mapping switch is now available next to the other Fake-IP settings. The default fake-IP filter also uses the corrected msftncsi hostnames.
- **Linux AppImage updates**: the AppImage now ships update metadata and a `.zsync` file, so AppImageUpdate can fetch and apply new releases.

### Improved

- **Core**: RainClash moves to mihomo 1.19.35 and the matching rain-core changes, with fixes for Hysteria fragmentation, hostname sniffing and XHTTP reconnects, plus the latest rain-core stability work.
- **Smart connection button**: the button rim shows a check while the connection is being verified and an error badge once it is broken. A newly selected node is checked only after the Core reports it applied, auto-heal now waits for your tap instead of running on its own, and the success check clears after ten seconds while error badges stay.
- **Android connection state**: a fresh connection is verified as soon as the service is up instead of waiting for the next scheduled check.

### Fixed

- **Setup**: changing the default HWID setting refreshes the imported subscription, so new profiles send the identity value you chose.
- **Dashboard**: seasonal effects remain visible above the blurred body fill on every page.

## v0.1.2

Thanks to @weazzy05 for the macOS Helper, TUN and Android tile fixes.

A maintenance release for the 0.1 line: TUN and platform fixes, a clearer Android tile, and routing and subscription edge cases.

### Fixed

- **Desktop TUN**: keeps the selected mode when the tunnel cannot start, offers Network settings, and falls back to the system proxy with the cause named.
- **Desktop TUN startup**: a profile import waits for a pending TUN launch before continuing; the route warning ignores only the tunnel the Core reports as active.
- **macOS Helper**: Helper installs and updates skip the launchd restart delay, and the sandboxed Core resolves its root so TUN starts.
- **Setup**: pasting a profile link no longer asks for the administrator password before setup finishes, and the region is chosen before the first subscription fetch so identity headers and Send HWID start from the right region.
- **Android tile**: the tile asks for VPN access first and starts after consent; with the permission granted or notifications refused, it toggles in place and keeps Quick Settings open. A pending consent survives the activity being recreated.
- **Android updates**: an update confirmation survives process death, so the install can continue after the app is recreated.
- **Profile routing**: MATCH rules point at the selected group, including through the setup contract that builds the profile.
- **Subscriptions**: a device-limit hit blocks further VPN starts, while HWID stubs and direct fallbacks are flagged instead of being accepted silently.
- **Dashboard**: Hide IP also masks the exit IP on the simple location card.
- **Service checks**: the Sberbank and Kinopoisk checks trust the Russian Trusted Root CA while captcha and challenge responses still count as restricted.
- **Short sheets**: the empty-state action stays visible when the sheet is short or the text is large.

## v0.1.1

Thanks to @weazzy05 for finding bugs and helping with macOS.

### Improved

- **Flutter 3.50.2**: the release moves to the current stable engine, and Linux Wayland resizing no longer
  freezes or lags.

### Fixed

- **macOS 27 startup and TUN**: RainClash starts its Core and raises TUN again; the app and the privileged Helper
  no longer require the peer PID macOS 27 does not report.
- **TUN switch**: when the privileged Core cannot start, TUN turns off instead of showing an active tunnel.

## v0.1.0

**Clean install required.** The update will not install over ReClash: Android rejects the RainClash package
(different application id and signature), and the desktop updater has no ReClash asset to install. Back up
ReClash, install RainClash manually, then restore.

### Breaking changes

- **New application identity**: RainClash uses `com.rainclash`, its own Windows AppId, macOS bundle and Helper, Linux
  package and application id, binaries, services and data directories. User-Agent, HWID input, TUN device, WebDAV
  root, backup names and update assets use the RainClash name. It installs beside ReClash, and existing ReClash
  settings are not read in place.
- **Manual migration**: ReClash does not auto-update to RainClash. Back up ReClash first, install RainClash, then use
  Restore. After a successful restore, remove the old ReClash installation yourself.
- **Links and provider contract**: The URL scheme is now `rainclash://`. Provider headers use the `rainclash-*`
  prefix; appearance, policy, power-button labels, wallpaper and widgets now come from the hosted file named by the
  `rainclash-config` header, not from the subscription response. Self-hosted update mirrors need
  `updates.prefer-mirror` to stay ahead of GitHub.

### New

- **Simple dashboard**: new installs open a big-button dashboard whose pages swipe for everyday controls, with an
  update button, adaptive glass, a traffic forecast that estimates when the quota runs out and a data usage sheet with
  7-day, 30-day and all-time charts. The smart power button reports Protected only after the connection is verified,
  heals a broken connection step by step, offers another server and resumes after renewal. The dashboard can also be
  installed as a local web page for your network.
- **Diagnostics**: a health card opens the connection path step by step, Android system checks (VPN access, competing
  VPNs, Private DNS, captive portals, battery restrictions, always-on VPN and lockdown), and environment conflicts
  with other VPNs, DPI bypass tools, hosts entries and foreign proxies, each with a fix, a retry and an undo. Reports
  can be sent, shared or saved.
- **Speed test**: latency, download and upload through a chosen route, with a history and a result page; the favorites
  band tests every favorite at once.
- **Profiles wallet**: profiles show as wallet passes with the provider logo and brand tint, while the classic grid
  stays behind a toggle, and each profile keeps its own favorites. Imports show a preview; a rejected import stays as
  a draft that retries and explains why. Android TV takes profiles from a phone instead of the camera.
- **Site lock**: pin sites or whole groups to chosen exits, with a kill switch that keeps them blocked outside the
  tunnel, presets that follow their own updates and a Claude preset.
- **Proxy chains**: build an entry, optional middle and exit chain, or use one a provider offers, and pick it in the
  main group.
- **Telegram without a VPN**: a local relay connects Telegram over WebSocket through a chain of secure and fallback
  routes, independent of the profile; on Android it survives kills, reboots and network changes.
- **Requests**: connections and DNS share one page with filters, path, timeline, traffic and address details, and
  actions to close connections or clear the DNS cache.
- **Auto routing**: scenarios that set groups, routes and per-network tunnel modes, imported as one bundle, edited on
  one page and followed live in the hub.
- **Desktop updates**: Windows, macOS and the Linux AppImage apply updates at launch, on quit or after idle time
  without interrupting a connection; the update sheet lists the notes of every skipped release, and mirrors race.
- **Provider platform**: providers deliver widgets, banners, notes, theme colors, power-button labels, favorites,
  chains and signed update mirrors through one hosted file.
- **Imports**: TrustTunnel links, extension nodes and share-link fields from MASQUE, Xray and INCY, mux.cool, freedom
  outbounds and WireGuard DNS and IPv6 endpoints import without dropping fields, and rain-core v1.19.34-rain.3
  (mihomo v1.19.34) validates a profile the way it will be applied.
- **Seasonal backgrounds, snow and donations**: seasonal effects behind the app, snowflakes you scatter by holding the
  power button during seasonal snow, and a donation page with regional payment cards, Tribute and crypto wallets.

### Improved

- **Defaults**: fresh installs use TUN takeover and strict routing on Windows; the Android VPN starts with IPv6 on and
  app bypass off, the system proxy stays off except on macOS, and page swipes are off.
- **macOS without a Developer ID**: ad-hoc builds install the privileged Helper and start the TUN after one
  administrator prompt.

### Fixed

- Linux: resizing or maximizing a window no longer freezes it on Wayland.
- Pinned proxy group headers no longer paint a rectangle over the wallpaper.
- Add-subscription and problem-report sheets keep their rounded card on a wide window.
- Adding or refreshing a profile waits for the Core to start, so the first import after setup works.

### Known issues

- Without a Developer ID, macOS builds stay ad-hoc: Gatekeeper blocks a downloaded DMG until Open Anyway, and an ad-hoc
  update asks for the administrator password again to refresh the Helper.
- Browsers with their own DNS-over-HTTPS can bypass the Linux site lock after an unexpected Core stop.
- On Windows, site-lock keyword and regex entries are enforced only while the Core runs.
