# opencode-engine

Self-contained OpenCode engine bundles for Android, assembled by CI from the
official upstream binary — no manual steps.

Each release (`engine-<upstream-version>`) carries one asset pair:

- `opencode-termux-<upstream-version>-aarch64.tar.gz` — `vendor/` with the
  official `opencode` binary, the musl loader, `libstdc++`/`libgcc` and
  `patchelf` (all from Alpine aarch64, latest stable).
- `SHA256SUMS.txt` — checksum of the bundle.

The loader's DNS paths are repointed from `/etc/…` to relative `etc/…`
(`scripts/patch_dns.py`), so the engine resolves names from the app's own
home/work directories on Android.

## How it is built

`scripts/build_bundle.py` (weekly GitHub Actions, `.github/workflows/engine-weekly.yml`):

1. Reads the latest `anomalyco/opencode` release.
2. Downloads `opencode-linux-arm64-musl.tar.gz` and verifies it against the
   official `SHA256SUMS`.
3. Resolves the latest Alpine `main/aarch64` packages `musl`, `libstdc++`,
   `libgcc`, `patchelf` and extracts their libraries.
4. Assembles `vendor/`, patches the loader DNS paths, smoke-tests
   `opencode --version` under qemu-aarch64, then publishes the release.

Attribution: the engine binary is OpenCode by anomalyco
(https://github.com/anomalyco/opencode); musl and Alpine packages keep their
own licenses. This repo only assembles and republishes them in bundle form
for the `system32vm/opencode-android` app, which verifies `SHA256SUMS.txt`
before installing and falls back to `nemoobc/opencode-termux`.
