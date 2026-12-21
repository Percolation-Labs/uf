# Optional desktop adapter

The generated desktop adapter is a Node consumer of UF. It is tested separately
from UF's OCaml core:

```sh
OPAMSWITCH="$(opam switch show)" node examples/desktop/check.mjs
```

Requires Node 22+, `unzip`, and UF's configured OCaml dependencies. The example
checks the generated bundle, scoped discovery, invocation and failure behavior
in a disposable project. Set `UF_EXAMPLE_PORT` if port 18986 is occupied.
