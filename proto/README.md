# Pinned OpenTelemetry Protocol schemas

Monit B1 is audited against `opentelemetry-proto` **v1.11.0**, commit
`790608c`.

Upstream: <https://github.com/open-telemetry/opentelemetry-proto/tree/v1.11.0/opentelemetry/proto>

The runtime does not compile generated protobuf objects. Field tables in
`src/ingestion/otlp.zig` are transcribed from the stable `common/v1`, `resource/v1`,
`logs/v1`, `trace/v1`, `metrics/v1`, and matching `collector/*/v1` schemas.

When updating the pin:

1. Diff those directories between the old and new tags.
2. Verify every added stable field is either described in `rule()` or is safe
   to handle as an unknown field.
3. Verify existing field numbers and wire types did not change.
4. Update collector response encoders if partial-success fields change.
5. Run the wire-reader tests, schema fixtures, and exporter compatibility
   smoke tests.

Unknown protobuf fields and deprecated groups are skipped, so additive schema
updates remain wire-compatible before their semantics are explicitly adopted.
