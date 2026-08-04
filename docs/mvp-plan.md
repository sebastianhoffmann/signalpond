# Monit MVP plan: a fixed-memory, real-time OTLP dashboard

Status: round-one proposal for discussion
Last updated: 2026-08-04

## 1. Product intent

Monit is a small, local-first observability dashboard inspired by the standalone Aspire Dashboard. It receives OpenTelemetry data from existing SDKs and exporters, keeps only a bounded recent window in memory, and presents that window in a browser. The complete runtime ships as one Zig binary with its HTML, CSS, and JavaScript embedded.

The defining constraint is stronger than merely “in-memory”: the process reserves its telemetry and serving memory at startup. Once initialized, ordinary ingestion, eviction, querying, and live updates must not grow the heap. When capacity is reached, the oldest data is overwritten or a bounded request is rejected; memory consumption remains predictable.

This is a short-term debugging tool, not durable observability storage. Restarting the process intentionally loses all telemetry.

## 2. Compatibility target

The external format is **OTLP (OpenTelemetry Protocol)**. The Aspire standalone container accepts logs, metrics, and traces through OTLP/gRPC and OTLP/HTTP and keeps telemetry in memory. Its usual host ports are `4317` for gRPC, `4318` for HTTP, and `18888` for the UI.

For the first usable MVP, Monit should implement:

- OTLP/HTTP over HTTP/1.1 on one configurable listener, default `0.0.0.0:4318`.
- Binary Protobuf requests (`Content-Type: application/x-protobuf`).
- `POST /v1/logs` with `ExportLogsServiceRequest`.
- `POST /v1/traces` with `ExportTraceServiceRequest`.
- `POST /v1/metrics` with `ExportMetricsServiceRequest`.
- Correct signal-specific Protobuf success and partial-success responses.
- Uncompressed bodies initially, with bounded gzip request support as a likely next compatibility item.
- A separate UI/API listener, default `127.0.0.1:18888`.

This transport is the best first slice because OTLP exporters are expected to support at least one of gRPC or HTTP/protobuf, with HTTP/protobuf preferred when only one is available. OTLP/gRPC requires HTTP/2 and gRPC framing in addition to the same Protobuf messages, so it should follow after the storage and viewing model is proven.

OTLP/HTTP JSON (`Content-Type: application/json`), OTLP/gRPC, TLS, profiles, and Aspire's resource-service protocol are not MVP requirements. They should remain possible without changing the internal telemetry model.

Primary references:

- [Aspire standalone dashboard](https://learn.microsoft.com/dotnet/aspire/fundamentals/dashboard/standalone)
- [OTLP specification](https://opentelemetry.io/docs/specs/otlp/)
- [OTLP exporter configuration](https://opentelemetry.io/docs/specs/otel/protocol/exporter/)
- [OpenTelemetry Protocol definitions](https://github.com/open-telemetry/opentelemetry-proto)

## 3. MVP user experience

A developer starts Monit with a fixed telemetry-retention budget:

```sh
monit --storage-memory 256MiB --otlp-http 0.0.0.0:4318 --http 127.0.0.1:18888
```

They point any OpenTelemetry-enabled application at it:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318
OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf
```

Opening `http://localhost:18888` shows three views:

1. **Logs** — newest-first structured log records, severity, service, timestamp, body, trace/span correlation, and attributes; pause/resume live tail and basic client-side filtering.
2. **Traces** — recent traces grouped by trace ID, with duration, root operation, service, status, span count, and a detail waterfall/span tree.
3. **Metrics** — known metric streams grouped by resource, scope, name, and attribute set, with a recent-value chart and raw point details.

The header always shows current memory use, retained counts, evictions, rejected records/requests, ingestion rates, connected browser clients, and the oldest retained timestamp. This makes bounded behavior visible rather than surprising.

## 4. Scope boundaries

### In scope

- Receive standards-compatible logs, spans, and metric points from normal OTLP exporters.
- Preserve resource and instrumentation-scope information needed to understand each item.
- Correlate logs to spans/traces using trace and span IDs.
- Reconstruct a trace from spans that can arrive out of order.
- Bound every request body, decoded field, collection, index, browser client, and response.
- Evict old telemetry automatically while the process continues accepting new telemetry.
- Serve embedded frontend assets and live data from the same executable.
- Provide enough self-observability to explain drops, evictions, parsing errors, and saturation.

### Explicitly out of scope for MVP

- Persistence, WAL, databases, or recovery after restart.
- Distributed deployment, clustering, replication, or multi-tenancy.
- Alerting, dashboards authored by users, query languages, or arbitrary aggregation.
- Full Aspire UI/API compatibility or its resource control features.
- Prometheus scraping/remote-write, Jaeger, Zipkin, or non-OTLP ingestion.
- Server-side full-text search.
- Production-grade identity, authorization, TLS termination, or Internet exposure.
- Profiles, even though OTLP is developing a profiles signal.

## 5. Proposed runtime architecture

```text
OTLP exporters
    |
    | HTTP/1.1 + protobuf
    v
bounded HTTP reader -> OTLP decoder -> normalizer -> signal stores
                                              |       (ring descriptors + byte arenas)
                                              v
                                       bounded indexes
                                              |
browser <--- streamed server-rendered HTML + SSE new-telemetry events
```

Use a single-threaded event loop for the MVP. It gives one owner for all ring buffers and indexes, removes locking from the memory model, and makes admission/eviction deterministic. Slow socket I/O must be non-blocking, and per-connection work must have a budget so a large export or slow browser cannot starve other connections. Multiple ingestion threads can be considered later only if measurements show the event loop is inadequate.

The code should have clear packages even though it produces one executable:

- `config`: CLI/environment parsing and budget validation.
- `server`: non-blocking HTTP parsing, routing, limits, and connection slots.
- `otlp`: pinned Protobuf schemas, purpose-built bounded decoder, and response encoder.
- `logs`: log descriptors, payload ownership, and log retention.
- `traces`: span descriptors, trace indexing, payload ownership, and retention.
- `metrics`: metric series, point descriptors, series indexing, and retention.
- `payload_ring`: shared sequential allocation/reclamation over mirrored memory.
- `stream`: live-update cursors and slow-client handling.
- `web`: streaming HTML routes, embedded assets, status JSON, and SSE handlers.
- `main`: memory partitioning, startup, event loop, and shutdown.

## 6. Fixed-memory design

### 6.1 Startup reservation

During initialization, reserve fixed application memory containing two categories:

- **Storage memory**, explicitly configured by the user and used only for logs, traces, metrics, and the indexes belonging to those signals. `--storage-memory` uses a default 3/8 logs, 1/2 traces, and 1/8 metrics split. Supplying all of `--logs-memory`, `--traces-memory`, and `--metrics-memory` selects exact per-signal capacities instead.
- **Operational memory**, calculated from bounded request, header, connection, and in-flight-request limits. It contains request buffers, HTTP state, response buffers, connection tables, decode scratch, and a small runtime reserve. It is added to rather than subtracted from the requested storage capacity.

Fixed descriptors, indexes, metric series, and operational pools are carved from one application heap. Variable signal payloads use separately owned, fixed-size Linux `memfd` mappings mirrored into adjacent virtual ranges. Descriptor/index bytes plus physical payload capacity equal the configured budget for each signal; the second virtual mapping does not double physical capacity. There is no fallback general-purpose allocator and no later heap growth. Allocation failure remains a normal, handled capacity outcome. Indexes are charged to their corresponding signal storage because their useful capacity scales with retained records.

The reported memory figure distinguishes total fixed application memory, configured storage, calculated operational memory, and each constituent pool. These figures exclude executable pages, thread stacks, allocator bookkeeping, and unavoidable kernel/socket memory; the goal is fixed application-controlled memory, not a byte-for-byte fixed whole-process RSS.

Tests should install a deliberately failing allocator as the global/fallback allocator immediately after initialization. Soak tests should assert that the address and size of the reserved heap never change and that all pool high-water marks remain within their startup partitions.

### 6.2 Storage layout

Logs and traces get:

- A circular array of fixed-size record descriptors.
- A mirrored circular byte arena for variable-length content such as names, bodies, attributes, events, and links, so wrapped allocations are still contiguous slices.
- Monotonic sequence numbers and generation-tagged handles so overwritten slots cannot be mistaken for live records.
- Fixed-capacity open-addressed indexes whose stale generation handles are ignored and lazily replaced.

Records own a compact encoded blob rather than many individual allocations. Insertion computes the required size before committing. To make room, it evicts the oldest complete records until both a descriptor and a suitable byte range are available. A single record larger than the per-record/request limit is rejected rather than evicting the entire store.

Metrics instead use a fixed series table, a fixed point-descriptor ring, and a mirrored point-payload buffer. Resource, scope, metric name, description, unit, type, and series identity are retained once per series. Repeated points reference that generation-checked series entry and store only their point-specific protobuf payload.

Avoid global string interning in the first implementation: reclaiming interned strings safely under independent ring lifetimes adds substantial complexity. A small bounded dictionary for common resource keys can be evaluated after profiling.

### 6.3 Signal representation

- **Logs:** one descriptor per `LogRecord`, retaining timestamps, observed timestamp, severity, body, attributes, flags, trace/span IDs, resource, and scope.
- **Spans:** one descriptor per span, retaining identity/parentage, times, kind, status, attributes, events, links, resource, and scope. A fixed trace index maps a trace ID to a generation-safe chain/list of currently retained spans. Incomplete traces are normal because spans arrive out of order and can be independently evicted.
- **Metrics:** store recent OTLP data points, not a second unbounded aggregation system. The series key is metric identity plus resource/scope and point attributes. Preserve metric type, temporality, monotonicity, timestamps, values, histogram buckets, quantiles, and exemplars when they fit configured limits. The UI plots retained points. Derived rates and histogram visualization can be bounded query-time calculations.

Resource and scope fields may initially be copied into every log/span record for simple lifetime rules. Metric resource and scope fields are stored once per series. If the remaining overhead proves material, introduce generation-counted resource/scope tables in a later optimization.

### 6.4 Backpressure and overload behavior

Every limit needs a deterministic outcome and a counter:

- Body exceeds configured encoded or decoded maximum: return `413` without buffering it fully.
- Unsupported content type/encoding: return `415`.
- Malformed Protobuf or invalid request: return `400` with an OTLP-compatible status body.
- Valid request with some unacceptable records/points: accept the rest and return `200` with `partial_success` and the correct rejected count.
- No free in-flight request slot: return `429` or `503` with `Retry-After`.
- Store full: evict oldest eligible records, increment eviction counters, then accept the new data.
- SSE client falls behind the retained sequence or exhausts its bounded output allowance: send a reset/gap event if possible, then have it reload the relevant server-rendered page; disconnect persistently slow clients.

Overwriting old data is expected retention behavior. Rejecting new valid data should occur only for item-size, structural-limit, or temporary ingestion-capacity reasons.

### 6.5 Purpose-built bounded Protobuf decoder

A purpose-built decoder is favored for the MVP. This does **not** mean implementing a general Protobuf runtime. It means implementing the Protobuf wire primitives and schema-aware readers for the OTLP request messages Monit accepts.

The small part is the wire format:

- Read and overflow-check varints and field tags.
- Read fixed-width 32/64-bit values.
- Read bounded length-delimited fields and submessages as slices of the already bounded request body.
- Skip unknown fields of every valid wire type for forward compatibility.
- Reject malformed lengths, invalid tags/wire types, truncated fields, excessive nesting, and numeric overflow.

The involved part is OTLP's schema breadth. Logs and spans are manageable, but metrics contain several point types, packed repeated numeric fields, one-of values, histograms, exponential histograms, summaries, and exemplars. Common `AnyValue` values can nest arrays and key/value lists. Resource and instrumentation-scope wrappers repeat across all three signals. A complete implementation will therefore be several thousand lines of deliberately repetitive decoding and tests even though the underlying wire parser is small.

The decoder should be a streaming/schema visitor rather than a generated object graph:

1. Keep the encoded request in a fixed per-connection/request buffer.
2. Walk resource and scope envelopes, carrying their views as context.
3. For each log, span, or metric point, make a bounded measurement/validation pass.
4. Reserve exactly one normalized record/blob in the target ring.
5. Decode directly into that destination and commit only after successful completion.
6. Rewalk the encoded slice when a second pass is needed; CPU is cheaper than transient heap and pointer-rich objects here.

Limits for nesting depth, attributes, events, links, buckets, quantiles, exemplars, string/byte lengths, and total normalized record size must be explicit inputs to decoding. The request-level parser must count rejected signal items correctly for OTLP partial-success responses.

The upstream `.proto` files remain the source of truth and are pinned in the repository. A build-time generator may produce field-number constants or decoder skeletons, but generated code is accepted only if its runtime behavior remains allocation-free, reviewable, and bounded. Unknown fields must continue to work when exporters use a newer compatible schema.

This approach costs more initial implementation and compatibility testing than adopting a generic Protobuf package. In return it avoids a decoded allocation tree, gives exact admission sizing, makes hostile-input limits local and auditable, and should be faster for Monit's decode-directly-to-storage path. Golden fixtures from several SDKs plus fuzzing of every wire primitive and nested message boundary are mandatory.

## 7. Ingestion/backend work (part 1)

### Milestone B0 — executable skeleton and memory contract

- Create the Zig build, CLI, startup banner, graceful shutdown, and embedded static-file proof.
- Parse memory/listener/request/client settings and calculate a concrete pool layout.
- Add a test mode that makes any post-initialization use of an unapproved allocator fail.
- Expose `GET /healthz` and `GET /api/v1/status` with build, uptime, capacity, used counts, evictions, and rejections.

Exit criterion: the server starts with a declared budget, serves health/status, and its bounded connection table survives repeated connect/disconnect tests without memory growth.

### Milestone B1 — OTLP/HTTP and Protobuf foundation

- Pin a known revision/release of `opentelemetry-proto`; document how field tables/decoder code are audited when it is updated.
- Implement the purpose-built bounded Protobuf wire reader and schema visitors described above, without constructing a general decoded object tree.
- Implement bounded HTTP/1.1 POST handling, content-length/chunked-body policy, keep-alive, timeouts, and maximum header/body sizes.
- Decode enough common/resource/scope and collector service messages for all three stable signals; unknown Protobuf fields must be skipped for forward compatibility.
- Encode valid empty/full-success, partial-success, and error responses with matching content type.
- Add official-style binary fixtures from at least .NET, Go, JavaScript, and Python exporters where practical.

Exit criterion: stock exporters can send uncompressed OTLP/HTTP protobuf batches and receive protocol-correct acknowledgements.

### Milestone B2 — bounded stores and streaming HTML proof

- Implement descriptor rings, byte arenas, atomic insert/rollback semantics, generation handles, and eviction counters.
- Normalize and retain logs, spans, and metric points with explicit per-field/per-item caps.
- Build trace/correlation and metric-series indexes.
- Add invariant/property tests for wraparound, stale handles, partial inserts, out-of-order spans, and tiny-memory configurations.
- Add deliberately unstyled server-rendered pages:
  - `GET /` responds `302 Found` with `Location: /traces`
  - `GET /logs`
  - `GET /traces`
  - `GET /metrics`
- Each route reaches directly into the corresponding store and incrementally writes primary display fields plus every retained resource, scope, record, or point component as lossless HTML text. It must not first collect matches, construct a response model, encode JSON, or buffer the complete page. B2 may use an intentionally crude representation such as hexadecimal for nested protobuf components; the UI milestones replace that diagnostic representation with readable field structure.
- Keep only traversal/generation state and the current bounded socket-output buffer while a response is in progress. If an entry is evicted before it is written, detect the stale generation safely and continue or emit a plain eviction-gap marker.
- Extend the existing `GET /api/v1/status` JSON response with retained counts, oldest/newest sequences, evictions, and store capacities. This remains the one machine-readable endpoint because the finished frontend may poll it for operational status.
- Test incremental rendering across output-buffer boundaries, HTML escaping, disconnect/backpressure resumption, and eviction while a page is being streamed.

The B2 HTML is intentionally a functionality proof, not a UI design. It may be verbose and ugly; its job is to demonstrate that all retained log, trace, and metric information can be read safely from fixed storage and streamed to a browser without a response-sized allocation.

Exit criterion: a sustained synthetic stream stays within its reserved region, old records are evicted correctly, and `/logs`, `/traces`, and `/metrics` stream the relevant retained data as valid, unstyled HTML.

### Milestone B3 — live delivery and operational hardening

- Add `GET /api/v1/stream` using Server-Sent Events (SSE).
- Stream actual newly committed log, trace, and metric information rather than invalidations that require a second HTTP request. Events may contain server-rendered HTML fragments for direct insertion by the frontend.
- Support SSE event IDs and reconnect; if the requested sequence has already been evicted, explicitly signal a gap so the browser can reload its server-rendered page.
- Keep operational status out of the telemetry stream; the frontend may poll `GET /api/v1/status` at a low frequency.
- Add ingestion rate/error/eviction counters and a debug diagnostics page or endpoint.
- Fuzz HTTP framing, Protobuf decoding, normalized blob decoding, streaming HTML escaping, and SSE resume cursors.
- Add request deadlines, connection idle deadlines, fairness budgets, and clean shutdown behavior.

Exit criterion: the UI can remain live during sustained ingestion, reconnect after interruption, and recover from ring wraparound without server memory growth.

## 8. Browser UI work (part 2)

Use semantic HTML, precompiled Tailwind CSS, and small vanilla ES modules. Tailwind is a build-time tool only; the generated minified CSS, HTML, JS, favicon, and source/license notices are embedded into the Zig binary. There is no Node.js or CDN dependency at runtime.

### Milestone U1 — shell and live status

- Responsive application shell with Logs, Traces, and Metrics navigation.
- Connection state, pause/resume, retained time range, memory pressure, and eviction/drop indicators.
- Turn the B2 server-rendered pages into a coherent interface without replacing their direct streaming route implementation.
- Poll the status endpoint for operational indicators; subscribe to SSE for new telemetry, batch live DOM updates on animation frames, and reconnect with backoff.
- Keep a bounded number of rows/points in the browser DOM; virtualization is optional if simple windowing performs well.
- Respect reduced motion and basic keyboard/focus accessibility.

### Milestone U2 — logs

- Newest-first table with time, severity, service, body, trace indicator, and expandable structured details.
- Client-side filtering for severity, service, text, trace ID, and attribute key/value over the currently loaded window.
- Live tail pauses automatically when the user scrolls away from the top; show a “new records” count until resumed.
- Links from correlated log records to trace detail.

### Milestone U3 — traces

- Trace list with start time, root/name fallback, services, duration, status, and retained span count.
- Trace detail with summary, span tree, CSS-based waterfall, span attributes/events/links, and related retained logs.
- Clearly label incomplete traces and missing parents caused by arrival order or eviction.

### Milestone U4 — metrics

- Metric/series browser with resource/service, name, unit, type, and last value.
- Lightweight SVG or Canvas plot implemented locally; no charting runtime dependency.
- Handle gauge, sum, histogram, exponential histogram, and summary points without pretending their semantics are interchangeable.
- Show temporality/monotonicity, point attributes, bucket/quantile details, and exemplars where retained.

Exit criterion for part 2: a developer can identify recent errors, navigate from a log to its trace, inspect a trace waterfall, and watch recent metric values update without reloading.

## 9. Build, packaging, and configuration

The final artifact is one native executable. A proposed source layout is:

```text
build.zig
build.zig.zon
src/
  main.zig
  config.zig
  server/
  otlp/
  model/
  store/
  web/
web/
  index.html
  app.js
  input.css
  generated.css
tests/
  fixtures/
docs/
```

Initial configuration surface:

| Option | Proposed default | Notes |
|---|---|---|
| `--storage-memory` | `256MiB` | Retained telemetry and its indexes; minimum `512KiB`; operational memory is added |
| `--logs-memory` | unset | Exact log storage, minimum `64KiB`; requires all three per-signal settings |
| `--traces-memory` | unset | Exact trace storage, minimum `64KiB`; requires all three per-signal settings |
| `--metrics-memory` | unset | Exact metric storage, minimum `64KiB`; requires all three per-signal settings |
| `--memory` | unset | Compatibility alias for `--storage-memory` |
| `--otlp-http` | `0.0.0.0:4318` | OTLP/HTTP listener |
| `--http` | `127.0.0.1:18888` | UI/API listener |
| `--max-request` | `4MiB` | Determines the size of each bounded in-flight request slot |
| `--max-record` | `1MiB` | Reject pathological single records/points |
| `--max-clients` | `64` | Shared bounded OTLP and browser connection table |
| `--max-sse-clients` | bounded from budget | Each client consumes a fixed slot |
| `--auth-token` | unset | No built-in MVP authentication; UI remains loopback-only and a reverse proxy handles external access control |

Environment-variable equivalents can use a `MONIT_` prefix. Print effective endpoints, exact pool sizes, limits, security warnings, and build/protocol versions at startup.

TLS is intentionally not part of the binary. HTTPS deployments terminate TLS at a reverse proxy; the deployment documentation must show safe listener binding and forwarding for both the UI/API and OTLP endpoints.

CORS is useful for browser-originated telemetry but deferred until after the MVP. When added, it must use an explicit origin allowlist, bounded configuration, and narrowly scoped methods/headers rather than a permissive wildcard default.

### 9.1 HTTP dependency acceptance gate

A small vendored HTTP dependency is acceptable, but no dependency is selected merely to avoid writing a parser. Before adoption it must demonstrate:

- An incremental non-blocking HTTP/1.1 parser that operates on caller-owned fixed buffers.
- No hidden heap allocations, unbounded collections, background threads, or per-request allocator ownership after initialization.
- Header count/bytes, request-line bytes, body bytes, chunk sizes, connection count, pipelining, and queued output can all be capped before consuming their payloads.
- Correct keep-alive, chunked transfer decoding, disconnect/error recovery, and protection against request smuggling ambiguities.
- An API that allows event-loop fairness and backpressure rather than reading or writing until completion.
- Competitive throughput and low copying on representative OTLP batches and UI/SSE traffic.
- A small auditable source surface, acceptable license, pinned version/commit, active enough maintenance, and a usable fuzz/test corpus.

Benchmark the best qualifying dependency against a minimal purpose-built server path before deciding. The benchmark must run with identical fixed connection/request/output buffers and include small concurrent exports, large batches, keep-alive, slow peers, and SSE clients—not only peak sequential requests. If no dependency passes the boundedness and performance gates, implement the deliberately narrow HTTP/1.1 subset Monit needs and fuzz it heavily.

## 10. Verification strategy

- **Unit tests:** Protobuf primitives, each OTLP message family, compact value/blob codec, ring wraparound, indexes, cursor ordering, trace reconstruction, and metric series identity.
- **Golden tests:** captured requests from multiple official OpenTelemetry SDK exporters and expected normalized/rendered output.
- **Property tests:** arbitrary insertion/eviction sequences maintain capacity and handle-generation invariants.
- **Fuzz tests:** HTTP parser, Protobuf decoder, decompression once enabled, attribute/value nesting, store/SSE cursor handling, and streaming HTML escaping.
- **Compatibility smoke tests:** send logs/traces/metrics from small .NET, Go, JavaScript, and Python samples using only standard OTLP environment variables.
- **Soak test:** run beyond several complete ring wraparounds under mixed telemetry while browsers connect/disconnect; reserved allocator use and retained counts remain bounded.
- **Overload test:** oversized batches, too many connections, slow uploads, slow SSE readers, high-cardinality metrics, and deeply nested/large values produce documented responses without corruption.
- **UI checks:** current Chromium/Firefox/WebKit, narrow viewport, keyboard navigation, reduced motion, disconnect/reconnect, and eviction-gap recovery.

The most important release gate is not throughput: it is demonstrating that long-running mixed ingestion cannot exceed the configured Monit-owned memory region or leave dangling references after eviction.

## 11. Suggested delivery order

1. Decide the round-one questions that affect the storage/protocol boundary.
2. Build B0 and establish the allocator/memory test contract before telemetry features.
3. Build B1 with logs first, then spans, then metric points, while sharing the common OTLP decoder.
4. Build B2 and exercise several full ring wraparounds before creating rich UI behavior.
5. Build B3 and U1 together to validate server-rendered pages plus SSE synchronization.
6. Add U2, U3, and U4 in that order.
7. Run compatibility, fuzz, and soak gates; then produce the first single-binary release.
8. Reassess gzip, OTLP/JSON, OTLP/gRPC, authentication, and performance from real usage.

## 12. Remaining open questions

### Product and compatibility

1. Should gzip-compressed OTLP/HTTP requests be pulled into MVP or remain the first compatibility follow-up? The OTLP server specification requires gzip support for a fully conforming implementation, but it adds bounded decompression work.
2. Is OTLP/HTTP JSON valuable for debugging with `curl`, or can binary fixtures and a later JSON transport cover that need?
3. Which exporter ecosystems must be in the first compatibility matrix: .NET, Go, Java, JavaScript, Python, Rust, or others?
4. Should the project deliberately use Aspire's familiar UI port `18888`, or use a distinct default to avoid collisions when comparing the two tools?

### Memory and retention semantics

5. Should the project also publish a best-effort maximum RSS estimate including stacks and OS/network overhead, in addition to the strict fixed-heap guarantee?
6. What should be the maximum accepted single request/record beyond the current bounded defaults?
7. Is copying resource/scope metadata into each record acceptable for MVP simplicity, despite the memory cost?

### Telemetry semantics

8. For traces, should the list show still-active/incomplete traces immediately or only traces that appear complete after an idle timeout/root-span arrival?
9. How should an out-of-order late span behave if its trace's earlier spans have already been evicted: create a new visibly incomplete trace, or retain it only as a standalone span?
10. How should attribute limits work: truncate long values, drop excessive attributes, or reject the containing record? The UI and partial-success response should make the policy visible.

### Networking and security

11. Should UI/API and OTLP share one port eventually, or remain separate for simpler limits and exposure rules?

### Zig and implementation choices

12. Which minimum Zig version should be pinned?
13. Which, if any, vendored HTTP dependency passes the acceptance gate and benchmark against a narrow local implementation?
14. Is a Node/Tailwind build dependency acceptable as long as the runtime remains one Zig binary, or should the repository pin the standalone Tailwind executable/use pre-generated CSS only?
15. Which target platforms follow Linux x86_64 (for example Linux/macOS/Windows on x86_64 and arm64)?
16. Should the first release include a Docker image around the single binary, even though the binary itself is the primary artifact?

## 13. Agreed round-one working decisions

Use these decisions until evidence or later discussion changes them:

- Standard OTLP compatibility, not Aspire-private API compatibility.
- OTLP/HTTP protobuf on `4318`; gzip next; JSON and gRPC later.
- Single-threaded, non-blocking runtime.
- The configured budget is telemetry storage only. Operational memory is derived from bounded request/client limits and added to the one startup allocation; there is no fallback allocator or later heap growth.
- Storage is split between logs, traces, and metrics, with each signal paying for its own indexes; aggregate and explicit per-signal capacities are configurable.
- Reject telemetry storage budgets below `512KiB`; direct small-capacity store tests still exercise tighter wraparound and eviction cases.
- Capacity-based per-signal eviction, oldest first within each signal.
- Preserve all stable log/trace/metric structures—including nested `AnyValue`, span events/links, all stable metric point types, and exemplars—subject to explicit depth/count/byte limits.
- Raw retained metric points plus bounded query-time visualization, not continuous server-side aggregation.
- Keep the UI/API unauthenticated and bound to loopback by default. Keep ingestion unauthenticated and bound to `0.0.0.0:4318` by default with a prominent exposure warning.
- TLS and any externally exposed UI/API access control are handled by a reverse proxy.
- CORS/browser OTLP support is useful but post-MVP.
- Use a purpose-built, schema-aware bounded OTLP Protobuf decoder; do not build a general object-allocating Protobuf runtime.
- Permit a vendored HTTP dependency only if it passes the boundedness, auditability, and representative performance gate; otherwise implement the narrow required server behavior locally.
- Directly streamed server-rendered pages for retained data, status as the sole JSON endpoint, and SSE carrying newly arrived telemetry.
- Tailwind at build time; no runtime web dependencies.
- Linux x86_64 first, while avoiding unnecessary platform-specific design.
