# Regional adaptation

A region profile keeps the sites and, on Android, the apps of your country outside the tunnel while the rest of the traffic follows your subscription. It changes routing defaults, not the interface language.

## What a region changes

| Part | What it does |
| --- | --- |
| Direct rules | Adds `GEOSITE` and `GEOIP` rules that send local sites to `DIRECT`. The first-run setup writes them into the global rules. |
| Bypass list | Keeps country-specific domains outside the tunnel, such as `zhihu.com` and `jd.com` in China. |
| Service checks | Starts with the services people in that country usually need. |
| IP lookup services | Starts with the region's list. |
| TUN MTU | China starts at 9000; the other shipped regions at 1500. |
| Android app selection | **Smart selection** matches installed apps against lists shipped with the app: package names, package prefixes and SDK class signatures. |

Direct rules are added by the first-run setup when the direct-routes option is on, or by a region preset in the rules editor. Changing the region later under **Settings → App region** applies the regional defaults for the bypass list, TUN MTU, service checks and IP lookup services, and replaces the previous region's direct rules with the new region's rules. Values you changed yourself stay. The direct-routes switch from the first-run setup controls whether the new region's rules are added.

## Shipped regions

| Code | Region | Direct rules | Local apps (Android) | Default service checks | Other |
| --- | --- | --- | --- | --- | --- |
| RU | Russia | `GEOSITE,category-ru`, `GEOIP,RU` | About 628 names, 24 prefixes and 24 SDK class signatures | YouTube, Discord, ChatGPT, Claude | Five IP lookup services |
| IR | Iran | `GEOSITE,category-ir`, `GEOIP,IR` | About 853 names, 12 prefixes and 9 SDK class signatures | YouTube, ChatGPT, Claude | — |
| CN | China | `GEOSITE,cn`, `GEOIP,CN` | 40 prefixes and 40 SDK class signatures; no name list | Google, YouTube, ChatGPT, Claude, bilibili | Five bypass domains, including Zhihu and JD |
| EG | Egypt | `GEOIP,EG` | 9 names | Google, YouTube, ChatGPT, Claude | — |
| OTHER | Other country | None | None | Google, YouTube, ChatGPT, Claude, Netflix | Neutral defaults |

The counts describe the lists shipped with the current 0.1.0 builds. They change between releases; Smart selection previews the current match before it saves anything.

A skip list keeps global apps such as Telegram, Google, Chrome, Netflix, Spotify and WhatsApp out of the local set, whatever the region. A provider can also ask the client, on Android, to treat its region's domestic apps as bypassed with `routing: domestic`; see [the provider manifest](../providers/manifest.md).

## Apply a region

- **First connection.** The setup wizard detects the region from the device time zone and locale, then preselects it. The region step adds direct rules, applies the bypass list and service defaults, and can keep local apps out of the VPN.
- **Later.** **Settings → App region** changes the regional defaults and replaces the region's direct rules. Values you changed yourself stay as they are.
- **Existing profile.** The rules editor's presets add the region's direct rules to the list you are editing.
- **Android apps.** **Access control settings → Smart selection** scans installed apps, previews how many go direct and how many use the VPN, and replaces both manual lists only after you confirm. The access mode does not change.

Smart selection needs the installed-apps permission. The scan stays on the device; RainClash has no analytics and does not upload the list.

## Limits

- Per-app routing is Android-only. Desktop clients route by rules, domains and the bypass list.
- The app ships lists for Russia, Iran, China and Egypt. Other countries get neutral defaults: no regional rules and no app list.
- A new app may be missing from the shipped lists. Review the preview before saving, and add an app to the bypass list manually if needed.
- The region does not change DNS. A profile keeps the DNS its provider sets unless you override it.
- The client does not create access. Whether a site opens depends on your server, its protocol and the network.
