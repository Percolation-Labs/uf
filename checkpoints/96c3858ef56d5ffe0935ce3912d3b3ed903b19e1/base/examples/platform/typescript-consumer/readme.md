# Optional TypeScript consumer

UF's core and core tests are OCaml. This example verifies the generated
TypeScript client separately: compile-time inputs, typed outcomes, bounded
waiting, cancellation, and live HTTP submit/resume behavior.

From the repository root, with Node 22+, `tsc`, Docker and UF's OCaml dependencies:

```sh
examples/platform/typescript-consumer/run
```

It creates a temporary platform project and database and removes them afterward.
Set `UF_EXAMPLE_PORT` if its default HTTP port 18984 is occupied.
