# Monit

A fixed-memory, local-first OTLP dashboard. Backend milestone B2 accepts and
retains identity- or gzip-encoded OTLP/HTTP protobuf logs, traces, and metrics. The UI
listener exposes deliberately unstyled, incrementally streamed `/logs`,
`/traces`, and `/metrics` pages as a storage proof; `/` redirects to `/traces`.

Requires the Zig snapshot declared in `build.zig.zon` or a compatible later 0.17 development snapshot.

```sh
zig build test
zig build run -- --storage-memory 256MiB --otlp-http 0.0.0.0:4318 --http 127.0.0.1:18888
```

For UI development, install the locked Bun dependencies and run the combined
Tailwind watcher and Zig server:

```sh
bun install
bun run dev -- --storage-memory 2MiB
```

Debug builds load `web/*.html` and `web/app.css` on demand after inotify marks
the individual file dirty. Release builds embed those files. Regenerate the
tracked minified stylesheet with `bun run css:build` before a release build.

`--storage-memory` controls retained telemetry only and defaults to a 3/8 logs,
1/2 traces, and 1/8 metrics split. Alternatively, specify all three of
`--logs-memory`, `--traces-memory`, and `--metrics-memory`. Operational memory
is calculated from the request and client limits and added to the fixed memory
budget.
`--memory` remains an alias for `--storage-memory`. Total storage below 512 KiB
or an explicit signal store below 64 KiB is rejected.

At startup, one application heap is reserved for fixed descriptors, indexes,
metric series, and the calculated operational pools. Variable payload portions
use fixed-size Linux `memfd` regions mapped twice adjacently; metadata memory
plus physical payload capacity equals each configured signal budget. Runtime
request bodies, HTTP state, response buffers, and connection slots are carved
from the heap; request handling performs no application heap allocations.
Chunked OTLP request bodies remain unsupported. The `--max-request` limit applies
to both the received body and the decompressed protobuf payload.

Logs and spans are generation-checked records in fixed descriptor rings backed
directly by mirrored payload buffers, so an allocation crossing the physical
boundary remains one contiguous slice. Metrics use a separate series table and
point-descriptor ring: resource, scope, name, description, and unit are stored
once per series rather than copied into every point. Trace and metric-series
indexes contain only generation-safe handles. HTML routes traverse these stores
directly and use bounded chunked output rather than collecting matches or
buffering a page.

The bounded decoder is audited against `opentelemetry-proto` v1.11.0; see
[`proto/README.md`](proto/README.md). Tests include exact payloads captured from
the stock .NET OTLP/HTTP exporter.
