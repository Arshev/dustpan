# dustpan

[![CI](https://github.com/Arshev/dustpan/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Arshev/dustpan/actions/workflows/ci.yml)
[![coverage](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/Arshev/dustpan/badges/coverage.json)](https://github.com/Arshev/dustpan/actions/workflows/ci.yml)

A small, no-nonsense disk cleanup tool for macOS.

Scans the usual places where junk piles up — caches, logs, old installers in
Downloads, build artifacts left by developer tools — shows you exactly what it
found, and removes only what you select. Nothing is uploaded anywhere.

**Status:** early design, nothing to install yet.

## Development

Requires Xcode 27 or newer: older toolchains build the app without its translations.

```sh
swift build                                  # build
swift test                                   # run the tests
scripts/coverage.sh --run-tests              # tests with coverage, gate and build/coverage/coverage.json
scripts/bundle-app.sh                        # universal build/dustpan.app
scripts/smoke-launch.sh                      # launch the bundled app, check it stays alive, stop it
scripts/check-localization.sh                # every UI string must use bundle: .module
DUSTPAN_RECORD_SNAPSHOTS=1 swift test        # re-record the snapshot references (review the diff)
```

Snapshot tests compare pixels only on the macOS major and Xcode major the references were recorded with
(macOS 26, Xcode 27). On any other system, and always in CI (`CI=true`), they log a warning and still check the
basic invariants (size, not blank). `DUSTPAN_REQUIRE_SNAPSHOTS=1` turns any such skip into a failure, for local
release checks.

CI builds, tests, enforces the coverage thresholds and publishes the coverage badge from the `badges` branch;
no external service is involved.

## License

[MIT](LICENSE)
