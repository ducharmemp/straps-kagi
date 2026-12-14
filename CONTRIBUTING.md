# Contributing to straps-kagi

This file holds the test commands for straps-kagi. Run them from the repository root. Every command passes `--no-write-lock-file`.

## Known issue

Against the sibling `../straps` checkout, `tests/permissions_spec.lua` (2 errors) and `tests/setup_spec.lua` (5 errors) fail. Their first errors read `straps.registry.define: tool.search: declare exactly one of capability or capability_resolver`. The other three specs pass. With the development shell's default `STRAPS_ROOT`, the flake's Straps input, `tests/permissions_spec.lua` fails to load because that Straps revision has no `tests/helpers/route_stub.lua`, so `nix flake check --no-write-lock-file path:.` fails too. Fixing the specs is a separate code change.

## Run the tests

```sh
nix develop path:. --no-write-lock-file --command env STRAPS_ROOT=../straps busted tests/transport_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_ROOT=../straps bash -c 'fail=0; for spec in tests/*_spec.lua; do busted "$spec" || fail=1; done; exit "$fail"'
nix flake check path:. --no-write-lock-file
nix build path:.#default --no-link --no-write-lock-file
```

Each spec runs in a separate headless Neovim. The flake checks the pinned default Neovim, Neovim 0.11 and a configured Nixvim startup. Run the baseline suite on Neovim 0.11 with:

```sh
nix develop path:.#nvim-0_11 --no-write-lock-file --command env STRAPS_ROOT=../straps bash -c 'fail=0; for spec in tests/*_spec.lua; do busted "$spec" || fail=1; done; exit "$fail"'
```

Fixtures use a fake curl and make no real Kagi requests.

## Check that an assertion can fail

Specs print `ASSERTIONS=N`. Set `STRAPS_KAGI_INVERT` to an assertion index to require that assertion to fail. Restore the environment and rerun the suite after these counterfactual checks.

## Verify the result

Apart from the known issue above, every spec reports no failures.

## Documentation

Behavior changes go in `doc/straps-kagi.txt` in the same change. Change `README.md` only when the change alters the pitch, the requirements, the install steps, the quick start, the headline features or a data disclosure; the README holds no full option reference, limits or edge cases.

## Not yet verified

Live hosted compatibility with Kagi and tests on platforms other than `x86_64-linux` remain unverified until recorded tests establish them. Local stdio, OAuth and general MCP server support are outside this release.
