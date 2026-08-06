# Signalpond

## Purpose

Signalpond is a live diagnostic server for OpenTelemetry data. It receives logs,
traces, and metrics through the OpenTelemetry Protocol (OTLP). It keeps recent
data in bounded stores and shows the data in a browser.

Use Signalpond to inspect an application while you develop or test it. You can also
use Signalpond in a production environment if its protocol support and retention
model satisfy your requirements.

Signalpond uses fixed limits for telemetry storage, request bodies, HTTP clients,
and response buffers. It allocates these resources at startup. The telemetry
stores do not grow after startup. When a store is full, Signalpond removes old data
to make space for new data.

## Requirements

Signalpond requires Linux. It uses Linux memory files and file change notifications.

Use the Zig snapshot that `build.zig.zon` specifies. You can also use a
compatible later development snapshot of Zig 0.17.

Bun is optional. You need Bun only when you change the user interface styles.

## Build and run

Run the tests:

```sh
zig build test
```

Start Signalpond:

```sh
zig build run -- --storage-memory 256MiB --otlp-http 127.0.0.1:4318 --http 127.0.0.1:18888
```

Open `http://127.0.0.1:18888/` in a browser. The root page redirects to the
traces page. Use `/logs`, `/traces`, and `/metrics` to open a specific page.

Send OTLP/HTTP protobuf requests to these endpoints:

| Data type | Endpoint |
| --- | --- |
| Logs | `/v1/logs` |
| Traces | `/v1/traces` |
| Metrics | `/v1/metrics` |

Signalpond accepts request bodies without compression. It also accepts gzip
compression. Signalpond does not accept chunked transfer encoding.

The maximum request body size is 4 MiB by default. Use `--max-request` to
change this limit.

UI authentication is disabled by default. Signalpond can authenticate the UI with
OpenID Connect. See [`AUTHENTICATION.md`](AUTHENTICATION.md) for configuration
and behavior.

Run this command to see all command-line options:

```sh
zig build run -- --help
```

## Memory limits

`--storage-memory` sets the total telemetry storage budget. The default budget
is 256 MiB. Signalpond divides this budget as follows:

| Store | Share | Default size |
| --- | ---: | ---: |
| Logs | 3/8 | 96 MiB |
| Traces | 1/2 | 128 MiB |
| Metrics | 1/8 | 32 MiB |

Use `--memory` as an alias for `--storage-memory`.

You can set a separate budget for each store. If you do this, specify all three
of these options:

- `--logs-memory`
- `--traces-memory`
- `--metrics-memory`

The total storage budget must be at least 512 KiB. Each separate store budget
must be at least 64 KiB.

Signalpond also reserves memory for active requests, HTTP connections, response
buffers, descriptors, and indexes. It calculates this memory from the request
and client limits. This operational memory is in addition to the telemetry
storage budget.

Signalpond does not allocate application heap memory while it handles requests. It
streams HTML responses in bounded chunks. It does not collect a complete page
in memory.

## Storage behavior

Logs and spans use fixed descriptor rings and fixed payload buffers. Metrics
use a fixed series table and a fixed point ring. A metric series stores its
resource, scope, name, description, and unit one time. Its points refer to this
series information.

Signalpond stores only recent telemetry data. It is a diagnostic view, not a
permanent telemetry archive.

## User interface development

Start the style watcher when you change the user interface styles:

```sh
bun run css:watch
```

Debug builds load user interface files from `src/ui/web/`. They use file change
notifications to reload a changed file. Release builds embed the user
interface files in the executable.
