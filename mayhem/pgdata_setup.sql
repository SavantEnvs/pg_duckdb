CREATE EXTENSION pg_duckdb;

CREATE TABLE t (a int, b text, c numeric, d timestamp);

INSERT INTO t SELECT i, 'row' || i, i * 1.5, '2024-01-01'::timestamp + i * interval '1 day' FROM generate_series(1, 100) i;

CREATE TABLE fz_rows (c_int4 int4, c_int8 int8, c_int2 int2, c_numeric numeric, c_float8 float8, c_float4 float4, c_text text, c_varchar varchar(16), c_bool bool, c_date date, c_ts timestamp, c_tstz timestamptz, c_time time, c_interval interval, c_uuid uuid, c_bytea bytea, c_json json, c_jsonb jsonb, c_int_arr int4[], c_text_arr text[]);

ANALYZE;
