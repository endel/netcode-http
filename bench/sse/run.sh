#!/bin/sh
# Every server at each count of open streams: ./run.sh 100 1000 ...
# COOL=40 waits before each, for the last one's ports to leave TIME_WAIT.
# FIRST=1 or 2 starts with the second or third server: whoever follows the
# heaviest run inherits what it left, so rounds.sh takes turns.
# netcode's needs `ctx.emitter`, on the every-core branch until it is merged:
#   (cd netcode && zig build -Drelease --fork=<quic-zig's every-core>)
cd "$(dirname "$0")"
for n in "$@"; do
  for i in 0 1 2; do
    case $(( (i + ${FIRST:-0}) % 3 )) in
      0) python3 client.py netcode ./netcode/zig-out/bin/sse-netcode "$n" "${SECS:-8}" ;;
      1) python3 client.py axum ./axum/target/release/sse-axum "$n" "${SECS:-8}" ;;
      2) python3 client.py topcoat ./topcoat/target/release/sse-topcoat "$n" "${SECS:-8}" ;;
    esac
  done
done
