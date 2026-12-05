# Preset fixture projects

Small fixtures under `test/projects/` isolate complementary backends for hermetic contact tests and opt-in real-server E2Es. See the [verification matrix](../../docs/presets.md#verification-matrix) for targets and assertions.

## Hermetic-only fixtures (no real-server E2E target)

- `python_ruff`
- `go_golangci`
- `ruby_sorbet`
- `vue_ts_tailwind_biome`

## Real-server E2E installation prerequisites

- **React (`react_ts_tailwind_eslint`, `react_ts_tailwind_biome`):** accept project-local `node_modules/.bin` or executables on `PATH`.
- **Nested TS/ESLint (`nested_ts_eslint`):** run `npm install --prefix test/projects/nested_ts_eslint/frontend`. A tree-sitter grammar is optional; assertions check LSP behavior, not syntax highlighting.
- **Angular (`angular_ts`):** run `npm install` under `test/projects/angular_ts` for project-local `typescript-language-server` and `ngserver`.
- **Vue ESLint (`vue_ts_tailwind_eslint`):** requires project-local `vue-language-server`, `typescript-language-server`, `vscode-eslint-language-server`, and `tailwindcss-language-server`.
- **Svelte (`svelte_ts_tailwind_eslint`, `svelte_ts_tailwind_biome`):** require project-local `svelteserver`, `tailwindcss-language-server`, and the selected ESLint or Biome backend.
- **Astro (`astro_ts_tailwind_eslint`, `astro_ts_tailwind_biome`):** require project-local `astro-ls`, TypeScript, `tailwindcss-language-server`, the selected ESLint or Biome backend, plus Prettier and its Astro plugin.
