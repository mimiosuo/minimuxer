#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
pin=9f275a79cc3a6dcc2a14440d8c58fd1778e76d2c
src="$(mktemp -d "${TMPDIR:-/tmp}/patched-idevice.XXXXXX")"
trap 'rm -rf "$src"' EXIT
test "$(uname -s)" = Darwin
git -C "$src" init -q
git -C "$src" remote add origin https://github.com/mimiosuo/idevice.git
git -C "$src" fetch --depth 1 origin "$pin"
git -C "$src" checkout --detach FETCH_HEAD
test "$(git -C "$src" rev-parse HEAD)" = "$pin"
export RUSTUP_TOOLCHAIN=1.97.1
rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-tvos aarch64-apple-tvos-sim aarch64-apple-darwin --toolchain "$RUSTUP_TOOLCHAIN"
(
  cd "$src"
  cargo test --locked -p idevice --no-default-features --features ring,remote_pairing,tunnel_tcp_stack,installation_proxy --lib
  just xcframework
  git diff --exit-code -- Cargo.lock
)
test -s "$src/swift/IDevice.xcframework/Info.plist"
test -s "$src/swift/IDevice.xcframework/ios-arm64/libidevice_ffi.a"
rm -rf "$root/DeviceGateway/IDevice.xcframework"
ditto "$src/swift/IDevice.xcframework" "$root/DeviceGateway/IDevice.xcframework"
echo "Built native idevice from $pin"
