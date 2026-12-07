# Apps outside the VPN

Keep an app out of the tunnel when it breaks through a proxy, or send only chosen apps through it. Per-app routing is Android-only; on a computer, rules match processes and domains.

## Android

**Access control settings** has three states:

| State | Effect |
| --- | --- |
| Only selected apps go through the VPN | Every other app stays outside the tunnel. Add an app to include it. |
| Selected apps are excluded from the VPN | Every app uses the tunnel except the listed ones. Add an app to exclude it. |
| Off | Your list is not applied; the profile's rules decide. |

Add the app in **Access control settings**, or use **Smart selection** to fill both lists from the region's shipped app data. Smart selection needs a supported region and the installed-apps permission. It previews how many apps go direct and how many use the VPN, and replaces both manual lists only after you confirm. The state does not change.

Android runs one VPN at a time. When another VPN app is connected, RainClash cannot capture traffic until that app disconnects.

## Windows, macOS and Linux

There is no per-app switch. Add a rule under **Rules**:

| Rule | What it matches |
| --- | --- |
| `PROCESS-NAME,app,DIRECT` | One process name. |
| `PROCESS-PATH,/path/to/app,DIRECT` | One executable path. |
| `PROCESS-NAME-REGEX,(?i)^app.*,DIRECT` | Every process name matching the expression. |
| `DOMAIN-SUFFIX,example.com,DIRECT` | The app's destinations, whatever the process. |

Process rules need **Find process** set to **Always** or **When required by rules** under **General**. Windows and Linux start on **Always**; other platforms start on **When required by rules**. An upgrade turns a stored **Off** on once, at the platform default. Keep the rule above the rule that would otherwise catch the traffic. A process rule follows the program that opens the connection; a domain rule follows the destination. Use a process rule when the app talks to many domains, and a domain rule when the process name changes between launches.

## When the app still fails

1. Open **Connections** and check the process and the rule that selected the route.
2. Turn the tunnel off and try again. If the app still fails, the cause is outside RainClash.
3. A bank, government or local service may reject a foreign exit address. Keep it outside the tunnel and use the local network.
4. If the app must use the tunnel but rejects the exit, change the server or its exit country. RainClash cannot make a service accept an address it blocks.

## Limits

- Per-app routing is Android-only. Desktop clients route by processes, domains and the bypass list.
- A site lock does not cover an app that access control excludes from the VPN.
- A provider can add recommended or required exclusions of its own; see [the provider manifest](../providers/manifest.md).
- The client controls the route, not the service. Some apps reject proxies, pin certificates, or refuse to run beside a VPN.
