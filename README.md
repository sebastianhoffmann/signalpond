# Monit

A fixed-memory, local-first OTLP dashboard. Backend milestone B1 accepts
uncompressed OTLP/HTTP protobuf logs, traces, and metrics on `/v1/logs`,
`/v1/traces`, and `/v1/metrics`. The embedded UI and health/status API remain
on the separate UI listener.

Requires the Zig snapshot declared in `build.zig.zon` or a compatible later 0.17 development snapshot.

```sh
zig build test
zig build run -- --storage-memory 256MiB --otlp-http 0.0.0.0:4318 --http 127.0.0.1:18888
```

`--storage-memory` controls retained telemetry only and defaults to a 3/8 logs,
1/2 traces, and 1/8 metrics split. Alternatively, specify all three of
`--logs-memory`, `--traces-memory`, and `--metrics-memory`. Operational memory
is calculated from the request and client limits and added to the fixed heap.
`--memory` remains an alias for `--storage-memory`.

The startup allocator reserves one application heap containing both the exact
requested storage budget and the calculated operational pools. Runtime request
bodies, HTTP state, response buffers, and connection slots are carved from that
heap; request handling performs no application heap allocations. Chunked and
compressed OTLP request bodies are deliberately rejected in B1.

The bounded decoder is audited against `opentelemetry-proto` v1.11.0; see
[`proto/README.md`](proto/README.md). Tests include exact payloads captured from
the stock .NET OTLP/HTTP exporter.
