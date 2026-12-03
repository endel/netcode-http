#!/bin/sh
# ROUNDS runs of every server at each count, then the median of each figure.
cd "$(dirname "$0")"
: "${OUT:=results.jsonl}"; export OUT; rm -f "$OUT"
for r in $(seq "${ROUNDS:-3}"); do FIRST=$r COOL="${COOL:-auto}" "${RUN:-./run.sh}" "$@" >/dev/null 2>&1; done
python3 - "$OUT" <<'PY'
import json, sys, statistics as st, collections
rows = collections.defaultdict(list)
for l in open(sys.argv[1]):
    r = json.loads(l); rows[(r["conns"], r["name"])].append(r)
print(f"{'conns':>6} {'server':<8} {'runs':>4} {'open':>6} {'ev/s':>7} {'p50':>6} {'p99':>6} {'p99.9':>6} {'max':>6} {'cores':>5} {'mem':>5} {'rss':>5}")
for (conns, name), rs in sorted(rows.items()):
    m = lambda k: st.median(r[k] for r in rs)
    print(f"{conns:>6} {name:<8} {len(rs):>4} {min(r['open'] for r in rs):>6} {m('events_s'):>7.0f} {m('gap_p50'):>6.2f} {m('gap_p99'):>6.2f} {m('gap_p999'):>6.2f} {m('gap_max'):>6.1f} {m('cores'):>5.2f} {m('mem'):>5.0f} {m('rss'):>5.0f}")
PY
