/*
 * File-input driver for pg_duckdb: a PostgreSQL backend in single-user mode with pg_duckdb preloaded.
 *
 * pg_duckdb only runs inside a Postgres backend (_PG_init refuses to load outside
 * shared_preload_libraries), so the fuzz target IS the Postgres backend: build.sh links the
 * (uninstrumented) backend objects with this main(), and Postgres's own main() is compiled with
 * -Dmain=pgfuzz_postgres_main.
 *
 *   <binary> <mode> <input file>
 *
 * Each execution copies the read-only template data directory (built by build.sh next to the binary:
 * <bindir>/../pgdata) into a fresh mkdtemp() directory under $TMPDIR, so an input's result never depends
 * on earlier inputs, then runs `postgres --single -j` on it with a script on stdin. The copy is removed
 * at exit. Modes:
 *   sql      the input IS the SQL script (Postgres SQL through pg_duckdb's planner/utility hooks)
 *   duckdb   the input is DuckDB SQL, run through duckdb.raw_query() and duckdb.query()
 *   parquet  the input is a Parquet file read with read_parquet()
 *   json     the input is a JSON file read with read_json()
 *   rows     the input is COPY text-format rows loaded into a many-typed heap table, then scanned by DuckDB
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <libgen.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern int pgfuzz_postgres_main(int argc, char *argv[]);

/* Postgres refuses to run as root (check_root() in its main.c). main.c is compiled with
 * -Dgeteuid=pgfuzz_geteuid -Dgetuid=pgfuzz_getuid so a fuzzer that runs targets as root still gets a backend; the data
 * directory copy is then owned by root too, which is what Postgres's ownership check wants. */
uid_t pgfuzz_geteuid(void)
{
	uid_t u = geteuid();
	return u == 0 ? 2000 : u;
}

uid_t pgfuzz_getuid(void)
{
	uid_t u = getuid();
	return u == 0 ? 2000 : u;
}

static char workdir[PATH_MAX];
static char template_dir[PATH_MAX];

static int rm_one(const char *p, const struct stat *st, int flag, struct FTW *ftw)
{
	(void) st; (void) flag; (void) ftw;
	return remove(p);
}

static void cleanup(void)
{
	if (workdir[0])
		nftw(workdir, rm_one, 32, FTW_DEPTH | FTW_PHYS);
}

static int copy_file(const char *src, const char *dst, mode_t mode)
{
	int in = open(src, O_RDONLY), out;
	char buf[65536];
	ssize_t n;
	if (in < 0)
		return -1;
	out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, mode & 0700 ? mode & 0700 : 0600);
	if (out < 0) { close(in); return -1; }
	while ((n = read(in, buf, sizeof buf)) > 0)
		if (write(out, buf, (size_t) n) != n) { n = -1; break; }
	close(in);
	close(out);
	return n < 0 ? -1 : 0;
}

static int copy_one(const char *p, const struct stat *st, int flag, struct FTW *ftw)
{
	char dst[PATH_MAX];
	(void) ftw;
	if (snprintf(dst, sizeof dst, "%s%s", workdir, p + strlen(template_dir)) >= (int) sizeof dst)
		return -1;
	if (flag == FTW_D)
		return (strcmp(p, template_dir) == 0) ? 0 : mkdir(dst, 0700);
	if (flag == FTW_F)
		return copy_file(p, dst, st->st_mode);
	return 0;
}

static void die(const char *what)
{
	fprintf(stderr, "pgfuzz: %s: %s\n", what, strerror(errno));
	exit(1);
}

static void write_all(int fd, const char *s, size_t n)
{
	while (n > 0)
	{
		ssize_t w = write(fd, s, n);
		if (w <= 0)
			die("write");
		s += w;
		n -= (size_t) w;
	}
}

static char *read_input(const char *path, size_t *len)
{
	FILE *f = fopen(path, "rb");
	char *buf = NULL;
	size_t cap = 0, n = 0, r;
	if (!f)
		die(path);
	for (;;)
	{
		if (n + 65536 + 1 > cap)
		{
			cap = (n + 65536 + 1) * 2;
			buf = realloc(buf, cap);
			if (!buf)
				die("realloc");
		}
		r = fread(buf + n, 1, 65536, f);
		n += r;
		if (r == 0)
			break;
	}
	fclose(f);
	buf[n] = 0;
	*len = n;
	return buf;
}

int main(int argc, char *argv[])
{
	char exe[PATH_MAX], exepath[PATH_MAX], script[PATH_MAX + 32], data[PATH_MAX + 32], tmpl[PATH_MAX];
	const char *mode, *tmp;
	char *in;
	size_t inlen;
	ssize_t n;
	int fd;

	if (argc != 3)
	{
		fprintf(stderr, "usage: %s sql|duckdb|parquet|json|rows <input file>\n", argv[0]);
		return 2;
	}
	mode = argv[1];

	n = readlink("/proc/self/exe", exe, sizeof exe - 1);
	if (n < 0)
		die("readlink /proc/self/exe");
	exe[n] = 0;
	strcpy(exepath, exe);
	if (snprintf(template_dir, sizeof template_dir, "%s/../pgdata", dirname(exe)) >= (int) sizeof template_dir)
		return 2;
	if (!realpath(template_dir, tmpl))
		die(template_dir);
	strcpy(template_dir, tmpl);

	in = read_input(argv[2], &inlen);
	if (strcmp(mode, "setup") == 0)
	{
		/* build.sh only: run the input on the template data directory itself (no copy) */
		strcpy(workdir, template_dir);
		snprintf(script, sizeof script, "%s/../setup_script.sql", template_dir);
		fd = open(script, O_WRONLY | O_CREAT | O_TRUNC, 0600);
		if (fd < 0)
			die(script);
		write_all(fd, in, inlen);
		mode = "-";
		goto run;
	}

	tmp = getenv("TMPDIR");
	if (!tmp || !*tmp)
		tmp = "/tmp";
	snprintf(workdir, sizeof workdir, "%s/pgfuzz.XXXXXX", tmp);
	if (!mkdtemp(workdir))
		die("mkdtemp");
	atexit(cleanup);
	if (nftw(template_dir, copy_one, 32, FTW_PHYS) != 0)
		die("copy template data directory");

	snprintf(script, sizeof script, "%s/fuzz_script.sql", workdir);
	fd = open(script, O_WRONLY | O_CREAT | O_TRUNC, 0600);
	if (fd < 0)
		die(script);

	if (strcmp(mode, "sql") == 0)
		write_all(fd, in, inlen);
	else if (strcmp(mode, "duckdb") == 0)
	{
		/* The input goes inside a dollar-quoted literal of a single -j command: it can't hold the
		 * quote tag or the -j command terminator (";" + two newlines) without escaping the literal. */
		if (memmem(in, inlen, "$fz$", 4) || memmem(in, inlen, ";\n\n", 3) || memchr(in, 0, inlen))
			return 0;
		const char *pre[] = {"SELECT * FROM duckdb.query($fz$", "SELECT duckdb.raw_query($fz$"};
		const char *post[] = {"$fz$);\n\n", "$fz$);\n\n"};
		for (int i = 0; i < 2; i++)
		{
			write_all(fd, pre[i], strlen(pre[i]));
			write_all(fd, in, inlen);
			write_all(fd, post[i], strlen(post[i]));
		}
	}
	else if (strcmp(mode, "parquet") == 0 || strcmp(mode, "json") == 0 || strcmp(mode, "rows") == 0)
	{
		char sql[8 * PATH_MAX];
		const char *ext = mode[0] == 'p' ? "parquet" : mode[0] == 'j' ? "json" : "tsv";
		int dfd;
		snprintf(data, sizeof data, "%s/input.%s", workdir, ext);
		dfd = open(data, O_WRONLY | O_CREAT | O_TRUNC, 0600);
		if (dfd < 0)
			die(data);
		write_all(dfd, in, inlen);
		close(dfd);
		if (mode[0] == 'p')
			snprintf(sql, sizeof sql,
					 "SELECT * FROM read_parquet('%1$s');\n\n"
					 "SELECT count(*) FROM read_parquet('%1$s') r;\n\n"
					 "CREATE TEMP TABLE fz_t AS SELECT * FROM read_parquet('%1$s');\n\n"
					 "SELECT * FROM fz_t;\n\n",
					 data);
		else if (mode[0] == 'j')
			snprintf(sql, sizeof sql,
					 "SELECT * FROM read_json('%1$s');\n\n"
					 "SELECT r FROM read_json('%1$s') r;\n\n"
					 "SELECT r['a'], r['b'] FROM read_json('%1$s') r;\n\n"
					 "CREATE TEMP TABLE fz_t AS SELECT * FROM read_json('%1$s');\n\n"
					 "SELECT * FROM fz_t;\n\n",
					 data);
		else
			snprintf(sql, sizeof sql,
					 "COPY fz_rows FROM '%1$s';\n\n"
					 "SELECT * FROM fz_rows;\n\n"
					 "SELECT count(*), min(c_int4), max(c_int8), sum(c_numeric), max(c_text), min(c_date),"
					 " max(c_ts), max(c_tstz), max(c_interval), count(c_uuid), max(length(c_bytea)) FROM fz_rows;\n\n"
					 "SELECT c_json, c_jsonb, c_int_arr, c_text_arr FROM fz_rows WHERE c_int4 > 0 ORDER BY c_text;\n\n"
					 "SELECT c_bool, count(*) FROM fz_rows GROUP BY c_bool;\n\n",
					 data);
		write_all(fd, sql, strlen(sql));
	}
	else
	{
		fprintf(stderr, "pgfuzz: unknown mode %s\n", mode);
		return 2;
	}
run:
	close(fd);
	free(in);

	fd = open(script, O_RDONLY);
	if (fd < 0 || dup2(fd, 0) < 0)
		die("stdin");
	close(fd);

	char *pgargv[] = {
		exepath, "--single", "-j", "-D", workdir,
		"-c", "shared_preload_libraries=pg_duckdb",
		"-c", "duckdb.force_execution=true",
		"-c", "duckdb.autoinstall_known_extensions=false",
		"-c", "duckdb.autoload_known_extensions=false",
		"-c", "duckdb.threads=1",
		"-c", "duckdb.max_memory=1024",
		"-c", "max_parallel_workers_per_gather=0",
		"postgres", NULL};
	return pgfuzz_postgres_main((int) (sizeof pgargv / sizeof pgargv[0]) - 1, pgargv);
}
