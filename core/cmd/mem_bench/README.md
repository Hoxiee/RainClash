# mem_bench

Load harness for the Core's mixed inbound. It measures the same engine the app
ships, in a child process, against a local sink: idle connections, throughput,
connection rate and the load footprint of a profile. The server and the driver
are the same binary; the driver starts itself with `-role server`.

## Build and run

```bash
dart tool/prepare.dart
cd core
go build -tags with_gvisor -o /tmp/mem_bench ./cmd/mem_bench
ulimit -n 1048576
/tmp/mem_bench -idle 1000,5000 -duration 8s -workers 64 \
  -out /tmp/mem-bench -name baseline
```

The result is a JSON file and a Markdown table in `-out`. Each run starts a
fresh Core and sink, so points from different builds are comparable.

`-profile-only` loads one profile and reports its memory after a settle; use it
for GEO and provider changes:

```bash
/tmp/mem_bench -profile-only -config /tmp/profile.yaml \
  -home /tmp/profile-home -out /tmp/mem-bench -name geo
```

The profile must name `mixed-port: 0`, disable `tun`, disable the external
controller and use `MATCH,DIRECT` (or a sink rule) for runtime phases. The
driver sets `DISABLE_LOOPBACK_DETECTOR=1` for its child because the sink and
the Core share loopback.

## Phases

- **idle**: 1000 and 5000 authenticated tunnels, each after one 64-byte echo,
  then held open. After two GCs the server reports RSS, live heap, goroutine
  stacks and goroutines; per-connection figures are the delta from a warm-up
  baseline.
- **throughput**: download over 1 and 16 streams, upload over 16 streams.
- **rate**: 64 workers, each a new CONNECT, a 1-byte request, a 64-byte answer
  and a close. The table reports connections per second, p50/p99 and server CPU
  per connection.
- **profile-only**: the profile's post-load footprint, read after two GCs.

## Measured on

Linux/amd64, 12 CPUs, Go 1.27.2, loopback; server `GOMAXPROCS` follows the
process environment. Throughput varies with host load; memory is stable to
about 5%. The sink and the Core share the machine, so absolute throughput is
an upper bound.

### `core/0193` (GEO list lifetime)

Real profile from the app: 668 proxies, `GEOSITE,category-ru`, `GEOIP,RU`, one
mrs rule-provider. `GEOSITE,cn` is a second profile. Two runs each; the table
shows the median.

| Profile | Before RSS | After RSS | Δ RSS | Live heap before → after |
|---|---:|---:|---:|---:|
| real, 668 proxies | 75.9 MiB | 56.4 MiB | −19.5 MiB (−25.7%) | 19.1 → 4.6 MiB (−76%) |
| `GEOSITE,cn` | 67.9 MiB | 51.0 MiB | −16.9 MiB (−24.9%) | 16.8 → 3.3 MiB (−80%) |

Across the repeated runs the before side ranged 74.3–76.2 MiB (real) and
66.8–69.5 MiB (`GEOSITE,cn`); the after side 56.2–59.6 and 50.5–51.3 MiB.
The live-heap reduction is the stable figure; RSS also carries file-backed
pages and allocator timing. Runtime before/after: idle 32.9 vs 32.8 KiB RSS
per connection and 8.8 KiB live heap per connection on both builds; rate and
throughput moved with host load (28–32k conn/s on both), CPU per connection
0.146 vs 0.156 ms. The patch changes cache lifetime, not the data path.

## Flags

| Flag | Meaning |
|---|---|
| `-idle` | comma-separated idle steps (default `1000,5000`) |
| `-duration` | budget split 25% down-1, 25% down-16, 20% up-16, 30% rate |
| `-workers` | connection-rate workers (default 64) |
| `-rate=false` | skip the rate phase |
| `-profile-only` | load `-config` and report its footprint |
| `-config` | driver: profile to load; server: internal |
| `-home` | mihomo home for the server process; a temp dir by default |
| `-out`, `-name`, `-label` | result paths and comparison label |
