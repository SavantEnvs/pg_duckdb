# DuckDB extensions for the pg_duckdb commit image: upstream's third_party/pg_duckdb_extensions.cmake
# minus httpfs, which the DuckDB build would clone from GitHub (no network at the air-gapped re-run)
# and which only reads remote files.
duckdb_extension_load(json)
duckdb_extension_load(icu)
