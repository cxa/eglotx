# Releasing Eglotx

Eglotx is distributed from Git as one multi-file Emacs VC package (`eglotx.el` main file), with signed tags and GitHub Releases; GNU ELPA, NonGNU ELPA, and MELPA are separate submission processes.

## Version policy

- Leave `eglotx.el` `Version:` at the latest released version during ordinary development: `package-vc`'s `:last-release` resolves the last commit that changed the main file's version header, not the newest Git tag.
- Keep future user-visible work under `Unreleased` until moved into a dated release section; tag `vVERSION` on that exact version-bump commit.

## Preflight

1. Update the `eglotx.el` version header, Changelog heading, and release notes together, then verify in the same shell session:

   ```sh
   EGLOTX_RELEASE_VERSION=X.Y.Z
   EGLOTX_RELEASE_DATE=YYYY-MM-DD
   make release-check \
     RELEASE_VERSION="$EGLOTX_RELEASE_VERSION" \
     RELEASE_DATE="$EGLOTX_RELEASE_DATE"
   ```

2. Run `make check` and confirm a clean worktree.
3. Push the release commit to `main` and wait for the `test` CI matrix to pass.

## Tag and GitHub Release

```sh
EGLOTX_RELEASE_VERSION=X.Y.Z
EGLOTX_RELEASE_TAG="v$EGLOTX_RELEASE_VERSION"
git tag -s "$EGLOTX_RELEASE_TAG" -m "Eglotx $EGLOTX_RELEASE_VERSION"
git push origin "$EGLOTX_RELEASE_TAG"
awk -v version="$EGLOTX_RELEASE_VERSION" '
  $0 ~ "^## \\[" version "\\] - " { emit = 1; next }
  emit && /^## \[/ { exit }
  emit && /^\[/ { exit }
  emit
' CHANGELOG.md |
  gh release create "$EGLOTX_RELEASE_TAG" \
    --verify-tag \
    --title "Eglotx $EGLOTX_RELEASE_VERSION" \
    --notes-file -
```

## Published-install smoke test

In a fresh `package-user-dir`, install the pushed release tag via `package-vc` (not the maintainer checkout) and verify that `eglotx`, `eglotx-presets`, and `eglotx-presets-mode` load while `test`, `benchmark`, and `ci` were not byte-compiled.
