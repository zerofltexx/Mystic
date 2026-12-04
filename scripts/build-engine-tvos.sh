#!/usr/bin/env bash
# Builds the engine's static library for Apple TV (aarch64-apple-tvos), where Package.swift links
# it for tvOS. Needs Xcode with the tvOS SDK, rustup, and CMake for the bundled libopus.
# Rust ships no prebuilt standard library for tvOS (a tier 3 target), so this builds it from
# source with nightly's -Zbuild-std; rustup installs that toolchain and its rust-src the first time.
# Groundwork: there is no tvOS app yet, and no simulator build.
set -euo pipefail

cd "$(dirname "$0")/../engine"
export CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}"
# The C code (libopus through CMake, ring's assembly) targets the same tvOS as Package.swift.
export TVOS_DEPLOYMENT_TARGET="${TVOS_DEPLOYMENT_TARGET:-27.0}"

target=aarch64-apple-tvos
toolchain="${MYSTIC_TVOS_TOOLCHAIN:-nightly}"
rustup toolchain install "$toolchain" --profile minimal --component rust-src >/dev/null
profile=release
[ "${1:-}" = "debug" ] && profile=debug
# panic_abort is built too because the release profile aborts on panic, as on the other platforms.
flags=(+"$toolchain" build -Zbuild-std=std,panic_abort --target "$target" --locked)
[ "$profile" = release ] && flags+=(--release)
cargo "${flags[@]}"

lib="target/$target/$profile/libmystic_ffi.a"
[ -f "$lib" ] || { echo "missing $lib" >&2; exit 1; }
echo "   $(du -h "$lib" | cut -f1) $lib"
