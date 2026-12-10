# syntax=docker/dockerfile:1.7
#
# Commit image for pg_duckdb (a PostgreSQL extension embedding DuckDB).
# Dependencies built once here, uninstrumented, under /opt/toolchains/deps (SPEC §6.2 item 19):
#   - PostgreSQL 18.1 (pinned tarball + sha256): the server the extension runs inside
#   - DuckDB at the submodule commit upstream pins (third_party/duckdb), static libs
# mayhem/build.sh then builds pg_duckdb itself with ASan+UBSan+SanCov and relinks the Postgres
# backend with a small file-input driver (mayhem/pgfuzz_main.c) as the fuzz target.
FROM ghcr.io/savantenvs/base:20261023

ARG COMMIT
ARG REPO_URL
ARG SOURCE_DATE_EPOCH
ARG SANITIZER_FLAGS
ARG COVERAGE_FLAGS=
ARG MAYHEM_JOBS=

USER root
RUN [ -n "$SOURCE_DATE_EPOCH" ] && repro-sources-list.sh || true ; \
    apt-get update && apt-get install -yq --no-install-recommends \
      flex bison libreadline-dev zlib1g-dev libssl-dev libcurl4-openssl-dev liblz4-dev \
      cmake ninja-build pkg-config git ca-certificates curl bzip2 python3 make \
 && rm -rf /var/lib/apt/lists/*

# PostgreSQL 18.1, uninstrumented. Source kept in $d/src, objects kept in $d/build: build.sh relinks
# the backend objects with the fuzz driver's main().
ARG PG_VER=18.1
ARG PG_SHA256=ff86675c336c46e98ac991ebb306d1b67621ece1d06787beaade312c2c915d54
RUN d=/opt/toolchains/deps/postgresql-${PG_VER} && mkdir -p "$d/src" "$d/build" \
 && curl -fsSL -o /tmp/pg.tar.bz2 https://ftp.postgresql.org/pub/source/v${PG_VER}/postgresql-${PG_VER}.tar.bz2 \
 && echo "${PG_SHA256}  /tmp/pg.tar.bz2" | sha256sum -c - \
 && tar -xjf /tmp/pg.tar.bz2 --strip-components=1 -C "$d/src" && rm /tmp/pg.tar.bz2 \
 && cd "$d/build" \
 && "$d/src/configure" --prefix="$d" --without-icu --with-lz4 --with-openssl \
      CC=clang CFLAGS="-O2 -g -gdwarf-3 -fno-omit-frame-pointer" \
 && make -j"$(nproc)" && make install \
 && chmod -R a+rX "$d"

# DuckDB at the commit upstream's third_party/duckdb submodule pins (v2.0.1), built the way upstream's
# Makefile builds it for DUCKDB_BUILD=ReleaseStaticSystem, minus httpfs (mayhem/duckdb_extensions.cmake)
# and jemalloc (hides allocations from ASan; upstream drops it for sanitizer builds too).
ARG DUCKDB_COMMIT=8d78114e90a53823803660bf821f6073ac87da8c
COPY --chown=0:0 mayhem/duckdb_extensions.cmake /tmp/duckdb_extensions.cmake
RUN d=/opt/toolchains/deps/duckdb-2.0.1 && mkdir -p "$d/src" && cd "$d/src" \
 && git init -q && git remote add origin https://github.com/duckdb/duckdb.git \
 && git fetch -q --depth 1 origin ${DUCKDB_COMMIT} && git checkout -q FETCH_HEAD \
 && test "$(git rev-parse HEAD)" = "${DUCKDB_COMMIT}" \
 && cp /tmp/duckdb_extensions.cmake "$d/pg_duckdb_extensions.cmake" \
 && CFLAGS="-g1 -gdwarf-3" CXXFLAGS="-g1 -gdwarf-3" \
    OVERRIDE_GIT_DESCRIBE=v2.0.1 DUCKDB_NEW_EXTENSION_BUILD=0 VCPKG_TOOLCHAIN_PATH= VCPKG_TARGET_TRIPLET= \
    CC=clang CXX=clang++ DUCKDB_CAPABILITIES="httplib;loadable_extensions" GEN=ninja \
    CMAKE_VARS="-DCXX_EXTRA=-fvisibility=default -DBUILD_SHELL=0 -DBUILD_PYTHON=0 -DBUILD_UNITTESTS=0 -DOVERRIDE_GIT_DESCRIBE=v2.0.1 -DPG_DUCKDB_STATIC_HTTPFS=ON -DENABLE_JEMALLOC=0" \
    DISABLE_SANITIZER=1 DISABLE_ASSERTIONS=0 EXTENSION_CONFIGS="$d/pg_duckdb_extensions.cmake" \
    make release \
 && find build/release \( -name '*.so' -o -name '*.duckdb_extension' \) -delete \
 && rm -rf build/release/repository .git \
 && find build/release -name '*.o' ! -path '*/src/CMakeFiles/duckdb.dir/*' -delete \
 && chmod -R a+rX "$d"

USER mayhem
WORKDIR /mayhem
COPY --chown=2000:2000 . /mayhem

RUN if [ -x /opt/mayhem/ccache/prefill ]; then /opt/mayhem/ccache/prefill bash mayhem/build.sh; \
    else bash mayhem/build.sh; fi

RUN if [ -f mayhem/test.sh ]; then bash mayhem/test.sh; else echo "no mayhem/test.sh — repo ships no functional tests"; fi

LABEL org.opencontainers.image.source="${REPO_URL}" \
      org.opencontainers.image.revision="${COMMIT}" \
      rlenv.tier="commit" \
      rlenv.source_date_epoch="${SOURCE_DATE_EPOCH}" \
      rlenv.user="mayhem"

USER mayhem
WORKDIR /mayhem
