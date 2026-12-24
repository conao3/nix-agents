# AGENTS.md

`nix-agents` is a home-manager module (`programs.agents`) for running coding agents as several instances. The module lives at the repository root: `default.nix` (config and activation wiring), `options.nix` (option declarations), `validation.nix` (evaluation-time assertions), `lib.nix` (`agentsLib` and settings flattening), `mcp.nix` (renderers per MCP format), `share.nix` (`agents-share` reconciliation application), and `merge.jq`. Tests live under `tests/` (`tests/default.nix` and `tests/pbt.py`).

## Conventions

- Commit messages, comments and documentation are in English.
- Options are documented in `options.nix` and summarized in `README.md`; change both together.
- Activation code changes nothing when `DRY_RUN` is set and prints what it would do; the `dry-run` check compares snapshots.
- JSON handed to activation scripts is generated with `builtins.toJSON` into store files, never interpolated into shell strings.
- Behaviour that only one agent needs belongs in the consumer's configuration through `executable`, `makeWrapperArgs`, `extraWrappers`, `settings` functions or its own `home.activation` entries.

## Verification

Run `make check` inside `nix develop`. It runs `nix flake check`, which evaluates `examples/minimal.nix`, `practical.nix`, `supported-agents.nix` and `extras.nix` with a minimal home-manager configuration, builds the activation package of `examples/basic.nix`, runs the `tests/` check suites (`validation`, `mcp-render`, `merge-and-formats`, `mcp-and-tokens`, `share-reconcile`, `unshare-and-backups`, `dry-run`, `wrappers-and-activation`, and `pbt`), checks that `README.md` contains each evaluated example verbatim, and checks formatting.

- When adding or changing an assertion in `validation.nix`, add a matching failure case with an `expected` error message substring to `cases` in `tests/default.nix`.
- When an example changes, paste the new file into the matching code block of `README.md`; the `readme-examples` check fails until they match.
- The configuration examples in `README.md` are those files; a new one becomes a file in `examples/` with its own `evalExample` check. The installation snippets (the consumer `flake.nix` and the NixOS / nix-darwin import) are checked in `tests/default.nix` and can also be tested against a scratch consumer flake with `--override-input nix-agents path:.`.
- Extend `examples/basic.nix` when adding an option.
