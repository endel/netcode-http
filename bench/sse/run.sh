#!/bin/sh
# Every server at each count of open streams: ./run.sh 100 1000 ...
cd "$(dirname "$0")"
for n in "$@"; do
  python3 client.py axum ./axum/target/release/sse-axum "$n" "${SECS:-8}"
  python3 client.py topcoat ./topcoat/target/release/sse-topcoat "$n" "${SECS:-8}"
  python3 client.py netcode ./netcode/zig-out/bin/sse-netcode "$n" "${SECS:-8}"
done
