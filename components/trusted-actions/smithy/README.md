# Trusted Actions Smithy model

[`model/main.smithy`](model/main.smithy) is the source of the Trusted Actions
HTTP API: the contract the server implements and the `rta` client calls. It is
a [Smithy](https://smithy.io/) 2.0 model.

```
smithy/model/*.smithy --make smithy-build--> openapi/openapi.json --make generate--> internal/openapi/api.go
```

Both generated files are committed. Edit the model, never the generated files.

## Layout

| Path | Purpose |
|------|---------|
| `model/main.smithy` | The model: service `com.redhat.rosa.trustedactions#TrustedActions`, protocol `aws.protocols#restJson1`, HTTP bearer auth |
| `smithy-build.json` | Build configuration and the Smithy-to-OpenAPI conversion settings |
| `conformance_test.go` | Asserts the generated OpenAPI spec and the generated Go server declare the same routes |
| `../openapi/openapi.json` | Generated OpenAPI 3.0 spec |
| `../internal/openapi/api.go` | Go server interface and types generated from the spec |

## Commands

Run from `components/trusted-actions/`.

```sh
make generate-all     # smithy-build, then generate
make smithy-build     # validate the model and regenerate openapi/openapi.json
make generate         # regenerate internal/openapi/api.go from openapi/openapi.json
make generate-check   # generate-all, then fail if either generated file changed
make validate-spec    # lint openapi/openapi.json
```

`smithy-build` needs the
[Smithy CLI](https://smithy.io/2.0/guides/smithy-cli/cli_installation.html)
(and so a JVM) on the `PATH`, or passed as `SMITHY=/path/to/smithy`. It
downloads the Smithy OpenAPI and AWS protocol libraries from Maven Central on
first use. `generate`, `build` and `test` use the committed
`openapi/openapi.json` and need neither.

## Changing the API

1. Edit `model/main.smithy`.
2. Run `make generate-all`.
3. Update handlers, the `rta` client and tests for any changed Go types.
4. Commit the model, `openapi/openapi.json` and `internal/openapi/api.go`
   together.

## Modelling notes

- URIs are relative to the `/api/v0/trusted-actions` base path. The OpenAPI
  `servers` block that carries it is added with `jsonAdd` in
  `smithy-build.json`.
- Every request, response and error body is a named structure bound with
  `@httpPayload` (`Execution`, `ExecutionRequest`, `Error`, ...). That keeps
  the OpenAPI schema names, and so the generated Go type names, stable and
  readable.
- Member names are the wire names (`target_cluster`, `has_more`), so no
  `@jsonName` is needed except for `_links`.
- Smithy has no `format` trait. The `uuid` and `uri` string formats and the
  `JWT` bearer format are added to the OpenAPI output with `jsonAdd`; Smithy
  logs a warning about this on each build. Code generated directly from the
  model sees those members as plain strings. A new UUID member needs its own
  `jsonAdd` entry.
- Smithy has no per-member `example` trait. Request, response and error
  examples are `@examples` on each operation, which become OpenAPI media-type
  examples. Where a single member benefits from an example, it is written into
  that member's documentation ("for example `get_pods`").
- Each documented error status has its own error shape; all carry the same
  `Error` body.
- The model documents the statuses listed on each operation. Statuses the
  server can also return but that have never been documented (for example
  `401` and `403` from the authentication and authorization middleware) are
  not modelled yet.
