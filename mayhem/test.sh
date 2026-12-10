#!/usr/bin/env bash
#
# mayhem/test.sh — known-answer tests of pg_duckdb, run through the ORACLE build (normal flags) that
# mayhem/build.sh left in mayhem/out/pg-test: a Postgres 18 backend in single-user mode with
# pg_duckdb preloaded and duckdb.force_execution=true, so each query is planned and executed by DuckDB
# through pg_duckdb. Every case asserts values in the backend's output: Postgres SQL through the
# planner hook (aggregates, a query without FROM — upstream #757), raw DuckDB SQL (duckdb.query),
# read_parquet / read_json on upstream's regression data, and a COPY'd many-typed table scanned by DuckDB.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
cd "$SRC"

emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

BIN=$SRC/mayhem/out/pg-test/bin/pg_duckdb_test
if [ ! -x "$BIN" ]; then
  echo "missing $BIN — run mayhem/build.sh first" >&2
  emit_ctrf pg_duckdb-known-answer 0 1
  exit 1
fi
O=$SRC/mayhem/oracle
LOG=$(mktemp -d)
trap 'rm -rf "$LOG"' EXIT

run() { "$BIN" "$1" "$2" > "$LOG/$3.out" 2>&1; }
run sql "$O/basic.sql" basic
run parquet "$SRC/test/regression/data/iris.parquet" parquet
run json "$SRC/test/regression/data/table.json" json
run rows "$O/rows.tsv" rows

passed=0 failed=0
check() {  # check <name> <log> <fixed string expected in the backend output>
  if grep -qF -- "$3" "$LOG/$2.out"; then passed=$((passed+1)); echo "PASS $1";
  else failed=$((failed+1)); echo "FAIL $1: expected '$3' in output"; sed -n 1,60p "$LOG/$2.out"; fi
}
check pg_aggregate_count      basic 'n = "100"'
check pg_aggregate_sum        basic 's = "5050"'
check pg_aggregate_max_text   basic 'mb = "row99"'
check query_without_from      basic 'no_from = "42"'
check filter_numeric          basic 'c = "10.5"'
check duckdb_query_int        basic 'answer = "42"'
check duckdb_query_text       basic 'word = "duckdb"'
check parquet_rowcount        parquet 'count = "150"'
check parquet_ctas_value      parquet 'variety = "Virginica"'
check json_scan_value         json 'b = "json_17"'
check json_subscript          json '"json_3"'
check rows_count              rows 'count = "2"'
check rows_min_int4           rows 'min = "1"'
check rows_sum_numeric        rows 'sum = "1012.50"'
check rows_jsonb              rows '{"k": [1, 2]}'
check rows_text_array         rows '{"a b",NULL}'

emit_ctrf pg_duckdb-known-answer "$passed" "$failed"
