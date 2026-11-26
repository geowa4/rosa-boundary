# Trusted Actions Smithy model

[`model/main.smithy`](model/main.smithy) is a [Smithy](https://smithy.io/) 2.0
model of the Trusted Actions HTTP API: the contract the server implements and
the `rta` client calls.

The OpenAPI definition in [`../openapi`](../openapi) remains the source for the
generated Go server interface and types (`make generate`). This model is an
equivalent description of the same contract, and a test fails when the two
drift apart.

## Layout

| Path | Purpose |
|------|---------|
| `model/main.smithy` | The model: service `com.redhat.rosa.trustedactions#TrustedActions`, protocol `aws.protocols#restJson1`, HTTP bearer auth |
| `smithy-build.json` | Build configuration and the Smithy-to-OpenAPI conversion settings |
| `openapi/TrustedActions.openapi.json` | Committed output of the conversion; regenerate it, do not edit it |
| `conformance_test.go` | Asserts the output matches `../openapi` and the generated server routes |

## Commands

Run from `components/trusted-actions/`. Building needs the
[Smithy CLI](https://smithy.io/2.0/guides/smithy-cli/cli_installation.html)
(and so a JVM); the test does not.

```sh
make smithy-build   # validate the model and regenerate openapi/TrustedActions.openapi.json
make smithy-check   # smithy-build, then fail if the output changed or the test fails
go test ./smithy/   # compare the committed output with ../openapi (also part of `make test`)
```

When the API changes, update `../openapi` and `model/main.smithy` together,
then run `make generate` and `make smithy-check`.

## What the test asserts

`TestSmithySpecMatchesOpenAPIContract` dereferences both documents and compares
the title and version, every operation (method, path, operationId, tags,
security, parameters, request body, response status codes) and the full JSON
schema of every parameter and body.

It does not compare descriptions, examples, the `servers` block, or component
names. The first letter of `operationId` is compared case-insensitively
(`Catalog` and `catalog`), because Smithy shape names are UpperCamelCase.

`TestSmithySpecMatchesServerRoutes` compares the model's operations with the
routes the generated chi server registers.

## Modelling notes

- URIs are relative to the `/api/v0/trusted-actions` base path, which the
  OpenAPI definition carries in its `servers` block.
- Member names are the wire names (`target_cluster`, `has_more`), so no
  `@jsonName` is needed except for `_links`.
- Smithy has no `format` trait. The `uuid` and `uri` string formats and the
  `JWT` bearer format are added to the OpenAPI output with `jsonAdd` in
  `smithy-build.json`; Smithy logs a warning about this on each build. Code
  generated directly from the model sees those members as plain strings.
- Each documented error status has its own error shape. All share the
  `kind`/`code`/`reason` body.
- The model follows the OpenAPI contract, not every response the server can
  produce. Statuses the contract does not document (for example `401` and
  `403` from the authentication and authorization middleware) are not modelled
  here either.
