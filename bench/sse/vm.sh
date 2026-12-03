#!/bin/sh
# run.sh for a Linux VM, with the binaries cross-built for it (RUN=./vm.sh ./rounds.sh ...):
#   cargo build --release --target aarch64-unknown-linux-musl, zig build -Dtarget=... --prefix zig-out-linux
cd "$(dirname "$0")"
T=target/aarch64-unknown-linux-musl/release
first=${FIRST:-0}
for n in "$@"; do
  for i in 0 1 2; do
    case $(( (i + first) % 3 )) in
      0) python3 client.py netcode ./netcode/zig-out-linux/bin/sse-netcode "$n" "${SECS:-8}" ;;
      1) python3 client.py axum ./axum/$T/sse-axum "$n" "${SECS:-8}" ;;
      2) python3 client.py topcoat ./topcoat/$T/sse-topcoat "$n" "${SECS:-8}" ;;
    esac
  done
done
