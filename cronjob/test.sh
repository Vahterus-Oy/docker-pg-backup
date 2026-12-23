#!/bin/bash
# End-to-end test against a throwaway PostgreSQL and S3 server. Needs Docker only.
#   ./test.sh [image]     (builds the image when none is given)
# shellcheck disable=SC2016 # the quoted snippets are run by `bash -c`
set -euo pipefail
cd "$(dirname "$0")"

IMAGE="${1:-}"
if [[ -z "$IMAGE" ]]; then
	IMAGE=pg-backup-cronjob:test
	docker build --quiet --tag "$IMAGE" . >/dev/null
fi
ID="pgbackup-test-$$"
PG_PASSWORD='p$ss"w0rd-test'
S3_SECRET=test-secret-key-0123456789
fails=0

cleanup() {
	docker rm --force --volumes "$ID-pg" "$ID-s3" >/dev/null 2>&1 || true
	docker volume rm "$ID-work" >/dev/null 2>&1 || true
	docker network rm "$ID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

check() {
	local name="$1"
	shift
	if "$@"; then echo "ok    $name"; else
		echo "FAIL  $name"
		fails=$((fails + 1))
	fi
}
sql() { docker exec "$ID-pg" psql -U postgres -v ON_ERROR_STOP=1 -At -d "$1" -c "$2"; }
# Same restrictions as in the cluster
job() {
	docker run --rm --network "$ID" --read-only --cap-drop ALL \
		--security-opt no-new-privileges -v "$ID-work:/work" \
		-e PGHOST="$ID-pg" -e PGUSER=postgres -e PGPASSWORD="$PG_PASSWORD" \
		-e AWS_ACCESS_KEY_ID=test-user -e AWS_SECRET_ACCESS_KEY="$S3_SECRET" \
		-e S3_ENDPOINT="$ID-s3:9000" -e S3_USE_HTTPS=False -e S3_REGION=us-east-1 \
		-e BUCKET=backups -e DUMPPREFIX=test -e CONNECT_TIMEOUT_SECONDS=20 \
		${JOB_ARGS[@]+"${JOB_ARGS[@]}"} "$IMAGE" "$@"
}
JOB_ARGS=()

docker network create "$ID" >/dev/null
docker volume create "$ID-work" >/dev/null
docker run -d --name "$ID-s3" --network "$ID" -e ROOT_ACCESS_KEY=test-user -e ROOT_SECRET_KEY="$S3_SECRET" \
	--entrypoint sh versity/versitygw -c 'mkdir -p /data/backups && exec versitygw --port :9000 posix /data' >/dev/null
docker run -d --name "$ID-pg" --network "$ID" -e POSTGRES_PASSWORD="$PG_PASSWORD" postgres:18 >/dev/null
until docker exec "$ID-pg" pg_isready -h 127.0.0.1 -q; do sleep 1; done

sql postgres 'CREATE DATABASE app' >/dev/null
sql postgres 'CREATE DATABASE "Mixed-Case db"' >/dev/null
sql postgres 'CREATE ROLE reporting LOGIN' >/dev/null
for db in app "Mixed-Case db"; do
	sql "$db" 'CREATE TABLE t AS SELECT g id, md5(g::text) v FROM generate_series(1,5000) g' >/dev/null
done
want=$(sql app "SELECT count(*)||md5(string_agg(v,'' ORDER BY id)) FROM t")

out=$(job backup 2>&1) && rc=0 || rc=$?
check "backup exits 0" test "$rc" = 0
((rc == 0)) || echo "$out"
objects=$(job list)
check "app is stored under the old name pattern" grep -qE "backups/$(date -u +%Y/%B)/test_app\.[0-9]{2}-[A-Z][a-z]+-[0-9]{4}-[0-9]{2}-[0-9]{2}\.dmp\.gz" <<<"$objects"
check "a database name with capitals and a space works" grep -q 'test_Mixed-Case db\.' <<<"$objects"
check "globals.sql is stored" grep -q 'backups/globals.sql' <<<"$objects"
check "postgres and templates are left out" bash -c '! grep -qE "test_(postgres|template)" <<<"$1"' _ "$objects"
check "the log has no warnings" bash -c '! grep -qi warning <<<"$1"' _ "$out"
check "the log holds no password or key" bash -c '! grep -qF -e "$2" -e "$3" <<<"$1"' _ "$out" "$PG_PASSWORD" "$S3_SECRET"
check "nothing is left in the work folder" test -z "$(docker run --rm -v "$ID-work:/work" --entrypoint ls "$IMAGE" -A /work)"

sql postgres 'CREATE DATABASE added_later' >/dev/null
job backup >/dev/null 2>&1
objects=$(job list)
check "a new database is in the next run" grep -q 'test_added_later\.' <<<"$objects"

key=$(grep -oE '[0-9]{4}/[A-Z][a-z]+/test_app\..*' <<<"$objects" | head -1)
job restore "$key" app_restored >/dev/null 2>&1 || true
check "restore gives the same rows" test "$(sql app_restored "SELECT count(*)||md5(string_agg(v,'' ORDER BY id)) FROM t")" = "$want"
sql app 'INSERT INTO t VALUES (0)' >/dev/null
check "restore refuses to overwrite a database" bash -c '! "$@" >/dev/null 2>&1' _ docker run --rm --network "$ID" -v "$ID-work:/work" \
	-e PGHOST="$ID-pg" -e PGUSER=postgres -e PGPASSWORD="$PG_PASSWORD" -e AWS_ACCESS_KEY_ID=test-user -e AWS_SECRET_ACCESS_KEY="$S3_SECRET" \
	-e S3_ENDPOINT="$ID-s3:9000" -e S3_USE_HTTPS=False -e S3_REGION=us-east-1 -e BUCKET=backups "$IMAGE" restore "$key" app
check "the database was not touched" test "$(sql app 'SELECT count(*) FROM t')" = 5001
job restore "$key" app --replace >/dev/null 2>&1 || true
check "restore --replace replaces it" test "$(sql app 'SELECT count(*) FROM t')" = 5000

JOB_ARGS=(-e AWS_SECRET_ACCESS_KEY=wrong)
job backup >/dev/null 2>&1 && rc=0 || rc=$?
check "a failed upload fails the run" test "$rc" != 0

# A role that may log in but not read: both the globals and a dump must fail
globals_before=$(docker exec "$ID-s3" cksum /data/backups/globals.sql)
sql postgres "CREATE ROLE weak LOGIN PASSWORD 'weak'" >/dev/null
JOB_ARGS=(-e PGUSER=weak -e PGPASSWORD=weak)
job backup >/dev/null 2>&1 && rc=0 || rc=$?
check "a failed dump fails the run" test "$rc" != 0
check "a failed run keeps the good globals.sql" test "$(docker exec "$ID-s3" cksum /data/backups/globals.sql)" = "$globals_before"

JOB_ARGS=(-e PGHOST=does-not-exist -e CONNECT_TIMEOUT_SECONDS=3)
job backup >/dev/null 2>&1 && rc=0 || rc=$?
check "an unreachable database fails the run" test "$rc" != 0

check "the image has no setuid files" test -z "$(docker run --rm --entrypoint find "$IMAGE" / -xdev -perm /6000 -type f 2>/dev/null)"
check "the image has no cron, sudo or gosu" bash -c '! docker run --rm --entrypoint bash "$1" -c "type cron crontab sudo gosu" >/dev/null 2>&1' _ "$IMAGE"
echo
if ((fails)); then
	echo "$fails check(s) failed"
	exit 1
fi
echo "all checks passed"
