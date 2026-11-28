# Contributing to world-portals

## Setup

Clone into `garrysmod/addons/world-portals`; GMod loads `lua/` in place, so there is no build step. The checks need the shared [`gmod-addon-tools`](https://github.com/AmyJeanes/gmod-addon-tools) module cloned beside it, and the `lua/mcp` tools type-check against [`GMod-MCP-Server`](https://github.com/AmyJeanes/GMod-MCP-Server), also beside it:

```bash
git clone https://github.com/AmyJeanes/gmod-addon-tools ../gmod-addon-tools
git clone https://github.com/AmyJeanes/GMod-MCP-Server ../GMod-MCP-Server
pwsh -File scripts/install-tools.ps1
```

`install-tools.ps1` provisions the pinned `glua_ls`, `glua_check` and GLua API stubs under `.tools/`, and is safe to re-run. For editor support, install the VS Code extension `Pollux.gmod-glua-ls`.

## Checks

CI runs both on every push and pull request to `main`:

- `pwsh -File scripts/glua-check.ps1` runs the static analyzer over the whole repository. Count the diagnostics it prints: hints don't fail the exit code.
- `pwsh -File scripts/typing-check.ps1` fails on untyped parameters and on types that resolve to `unknown`.

There is no automated test runner, so behaviour changes are verified in game.

Code style follows the [shared GMod addon conventions](https://github.com/AmyJeanes/gmod-addon-tools/blob/main/docs/gmod-addon-conventions.md).

## Generated files

Don't hand-edit these; CI regenerates them:

- `types/wp_hook_overloads.lua`, from the `wp-*` hook call sites (`scripts/generate-hook-types.ps1`).
- The API reference pages in the [wiki](https://github.com/AmyJeanes/world-portals/wiki), from the `---@class` / `---@field` annotations (`scripts/generate-wiki-api.ps1`).
- The shared conventions block at the bottom of `AGENTS.md`, from `gmod-addon-tools`.

## Publishing

world-portals has no Workshop item of its own; it ships bundled with [Doors](https://github.com/AmyJeanes/Doors).

- **Beta:** a green push to `main` triggers Doors' beta publish, which bundles the current world-portals `main`.
- **Stable:** publishing a full GitHub release (not a prerelease) on either repository publishes the stable item with the latest release of both. Draft the release from `RELEASE_TEMPLATE.md`; the first paragraph of its `## Summary` becomes the Steam change note, so keep it plain prose.
