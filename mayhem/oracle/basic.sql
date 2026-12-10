SELECT count(*) AS n, sum(a) AS s, max(b) AS mb FROM t WHERE a > 0;

SELECT 40 + 2 AS no_from;

SELECT a, c FROM t WHERE a = 7;

SELECT * FROM duckdb.query($q$ SELECT 6 * 7 AS answer, 'duck' || 'db' AS word $q$);

