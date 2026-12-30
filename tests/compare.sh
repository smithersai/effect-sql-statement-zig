#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d /tmp/effect-sql.XXXXXXXX)
cleanup() {
  if test -f "$tmp/data/postmaster.pid"; then
    pg_ctl -D "$tmp/data" -m fast -w stop || return 1
  fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
cp tests/{package.json,package-lock.json,compare.mjs,postgres.mjs} "$tmp"
npm ci --prefix "$tmp" --ignore-scripts --no-audit --no-fund
zig build-exe --dep effect_sql_statement -Mroot=tests/vectors.zig -Meffect_sql_statement=src/root.zig -femit-bin="$tmp/vectors"
"$tmp/vectors" > "$tmp/queries.jsonl"
node "$tmp/compare.mjs" "$tmp/queries.jsonl" "$tmp/pg.json"
if [[ ${1:-} == --postgres ]]; then
  initdb -D "$tmp/data" --no-locale -E UTF8 --auth-local=peer --auth-host=reject > "$tmp/init.log"
  pg_ctl -D "$tmp/data" -o "-h '' -k $tmp -p 5432" -l "$tmp/server.log" -w start
  node "$tmp/postgres.mjs" "$tmp" "$tmp/pg.json"
fi
