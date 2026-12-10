#!/usr/bin/env bash
#
# mayhem/build.sh — build pg_duckdb and its fuzz target.
#
# pg_duckdb is a Postgres extension that only runs inside a backend, so the target is the Postgres
# backend itself (PostgreSQL 18.1, prebuilt uninstrumented under /opt/toolchains/deps by the Dockerfile)
# relinked with mayhem/pgfuzz_main.c and loading pg_duckdb.so, which is built here from upstream's
# Makefile against the prebuilt static DuckDB.
#   mayhem/out/pg/       fuzz build: pg_duckdb with $SANITIZER_FLAGS + SanCov + DWARF 3
#   mayhem/out/pg-test/  oracle build: pg_duckdb with the project's normal flags (mayhem/test.sh)
# Each tree is a relocatable Postgres layout (bin/ lib/ share/) plus the template data directory pgdata/.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX MAYHEM_JOBS COVERAGE_FLAGS

PGD=/opt/toolchains/deps/postgresql-18.1
DDB=/opt/toolchains/deps/duckdb-2.0.1/src
DDB_BUILD=$DDB/build/release
cd "$SRC"
M=$SRC/mayhem
mkdir -p "$M/work"

# The upstream Makefile builds DuckDB from the third_party/duckdb submodule; point it at the prebuilt
# static DuckDB instead (same commit, same build options) and keep make from touching the submodule
# (-o: treat as up to date, never remake).
DUCKDB_LINK="$DDB_BUILD/src/CMakeFiles/duckdb.dir/duckdb_static_extension_loader.c.o \
  $DDB_BUILD/src/CMakeFiles/duckdb.dir/__/extension/loader/static_extension_autoregister.cpp.o \
  $(ls $DDB_BUILD/extension/*/lib*_extension.a | tr '\n' ' ') \
  $DDB_BUILD/src/main/http/libduckdb_httplib.a $DDB_BUILD/src/main/extension/libduckdb_loadable_extensions.a \
  $DDB_BUILD/src/libduckdb_static.a -lssl -lcrypto -lcurl -Wl,-rpath,$PGD/lib -L$PGD/lib -lstdc++ -llz4"
build_ext() {  # build_ext <source dir> <extra compile+link flags>
  make -C "$1" -j"$MAYHEM_JOBS" \
    -o .git/modules/third_party/duckdb/HEAD -o "$DDB_BUILD/src/libduckdb_static.a" \
    PG_CONFIG="$PGD/bin/pg_config" CC="$CC" CXX="$CXX" \
    DUCKDB_BUILD=ReleaseStaticSystem DUCKDB_BUILD_DIR="$DDB_BUILD" \
    PG_DUCKDB_VERSION="$(git -C "$SRC" describe --always 2>/dev/null || echo unknown)" \
    PG_CPPFLAGS="-isystem $DDB/src/include -isystem $DDB/third_party/re2 -isystem $DDB/third_party/fmt/include" \
    PG_DUCKDB_LINK_FLAGS="$DUCKDB_LINK" \
    COPT="$2" all
}

# Relocatable Postgres layout <dir> holding a backend linked with the driver, the extension and a
# template data directory. layout <dir> <binary name> <ext dir> <compiler flags>
layout() {
  local out=$1 name=$2 ext=$3 flags=$4 w=$M/work/$2
  mkdir -p "$out/bin" "$out/lib" "$out/share" "$w"
  cp -a "$PGD/share/." "$out/share/"
  cp -a "$PGD"/lib/*.so "$out/lib/"
  cp -f "$ext/pg_duckdb.so" "$out/lib/"
  cp -f "$SRC/pg_duckdb.control" "$SRC"/sql/pg_duckdb--*.sql "$out/share/extension/"
  # Postgres's main() becomes pgfuzz_postgres_main(); the driver's main() runs it.
  $CC $flags -I"$PGD/build/src/include" -I"$PGD/src/src/include" -D_GNU_SOURCE \
    -Dmain=pgfuzz_postgres_main -Dgeteuid=pgfuzz_geteuid -Dgetuid=pgfuzz_getuid -D__ubsan_default_options=pgfuzz_postgres_ubsan_default_options \
    -c "$PGD/src/src/backend/main/main.c" -o "$w/pg_main.o"
  $CC $flags -c "$M/pgfuzz_main.c" -o "$w/pgfuzz_main.o"
  $CXX $flags -c "$M/lsan_off.cc" -o "$w/lsan_off.o"
  # The backend's own link line (from its build tree), with main.o swapped for the driver objects.
  local link
  link=$(cd "$PGD/build/src/backend" && make -s -n -W main/main.o postgres | grep -E -- '-o postgres$' | tail -1)
  [ -n "$link" ] || { echo "could not read the Postgres backend link line" >&2; exit 1; }
  link=$(echo "$link" | sed -E 's/^[^ ]+ //; s/ -o postgres$//; s#(^| )[^ ]*main/main\.o( |$)# #')
  (cd "$PGD/build/src/backend" && eval "$CXX $flags $w/pgfuzz_main.o $w/pg_main.o $w/lsan_off.o $link -o $out/bin/$name")
  # Template data directory: initdb with the stock (uninstrumented) server, then create the extension
  # and the fixed tables with the relinked binary (setup mode works on the template in place).
  if [ ! -f "$out/pgdata/PG_VERSION" ]; then
    rm -rf "$out/pgdata"
    "$PGD/bin/initdb" -D "$out/pgdata" -U postgres -A trust --no-locale -E UTF8 --no-sync >/dev/null
    "$out/bin/$name" setup "$M/pgdata_setup.sql" > "$w/setup.log" 2>&1 || { cat "$w/setup.log"; exit 1; }
    if grep -q 'ERROR' "$w/setup.log"; then cat "$w/setup.log"; exit 1; fi
  fi
}

# 1) Fuzz build: upstream tree, instrumented.
FUZZ_FLAGS="$SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS"
build_ext "$SRC" "$FUZZ_FLAGS"
layout "$M/out/pg" pg_duckdb_fuzz "$SRC" "$FUZZ_FLAGS -O1"

# 2) Oracle build: a copy of the extension sources, the project's normal flags.
T=$M/build-test
mkdir -p "$T"
# (sources only: the fuzz build leaves its instrumented objects next to them)
(cd "$SRC" && find src include sql Makefile Makefile.global pg_duckdb.control -type f \
   ! -name '*.o' ! -name '*.bc' ! -name '*.so' ! -path '*/.deps/*' -print0 \
   | xargs -0 cp -a --parents --update=older -t "$T")
build_ext "$T" "$COVERAGE_FLAGS"
layout "$M/out/pg-test" pg_duckdb_test "$T" "-O2 $COVERAGE_FLAGS"

ls -l "$M/out/pg/bin/pg_duckdb_fuzz" "$M/out/pg-test/bin/pg_duckdb_test"
