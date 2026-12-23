#!/bin/bash
# Logical PostgreSQL backups to S3-compatible storage. Runs once and exits, so
# a Kubernetes CronJob (or any other scheduler) can start it and see whether it
# worked.
#
#   pg-backup backup
#   pg-backup list [YYYY/Month]
#   pg-backup restore <object key> <target database> [--replace]
#
# Credentials come from the environment only and are never written to disk or
# passed as an argument. psql, pg_dump and pg_restore read PGHOST, PGPORT,
# PGUSER and PGPASSWORD; s3cmd reads AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY. s3cfg holds references to variables, not values.
#
# The script never starts a second shell, so runtime security tools do not
# have to make an exception for it. The one shell left is inside PostgreSQL:
# pg_dumpall runs `sh -c "pg_dump -V"` to compare versions.

set -uo pipefail
umask 077

: "${WORK_DIR:=/work}"
: "${DUMPPREFIX:=PG}"
: "${CONNECT_TIMEOUT_SECONDS:=120}"

log() {
	printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

die() {
	log "ERROR $*" >&2
	exit 1
}

require() {
	local name
	for name in "$@"; do
		[[ -n "${!name:-}" ]] || die "$name is not set"
	done
}

s3() {
	s3cmd --config /etc/pg-backup/s3cfg --no-progress "$@"
}

# A pod that has just started can be a few seconds ahead of its network policy
wait_for_database() {
	local deadline=$((SECONDS + CONNECT_TIMEOUT_SECONDS))
	until pg_isready --quiet --timeout=5; do
		((SECONDS < deadline)) || die "database ${PGHOST} not reachable after ${CONNECT_TIMEOUT_SECONDS} s"
		sleep 2
	done
}

# Dump to a file first: a dump that fails halfway must never reach the bucket
backup_globals() {
	local file="${WORK_DIR}/globals.sql"
	pg_dumpall --no-password --globals-only --file="$file" &&
		[[ -s "$file" ]] &&
		s3 put "$file" "s3://${BUCKET}/globals.sql"
	local status=$?
	rm -f "$file"
	return $status
}

backup_database() {
	local db="$1" key="$2"
	local file="${WORK_DIR}/current.dmp"
	pg_dump --no-password --format=custom --file="$file" --dbname="dbname='${db//\'/\\\'}'" &&
		pg_restore --list "$file" >/dev/null &&
		gzip "$file" &&
		s3 put "${file}.gz" "s3://${BUCKET}/${key}"
	local status=$?
	((status == 0)) && log "stored ${key} ($(stat -c %s "${file}.gz") bytes)"
	rm -f "$file" "${file}.gz"
	return $status
}

backup() {
	require PGHOST PGUSER PGPASSWORD BUCKET S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
	wait_for_database

	local stamp folder list db
	local -a databases=() failed=()
	stamp=$(date -u +%d-%B-%Y-%H-%M)
	folder=$(date -u +%Y/%B)

	# Read on every run, so a new database is in the next backup
	list=$(psql --no-password --no-psqlrc --dbname=postgres --tuples-only --no-align --command="
		SELECT datname FROM pg_database
		WHERE datallowconn AND NOT datistemplate AND datname <> 'postgres'
		ORDER BY datname") || die "could not list the databases"
	[[ -n "$list" ]] || die "no databases to back up"
	mapfile -t databases <<<"$list"
	log "backing up ${#databases[@]} database(s) from ${PGHOST} to s3://${BUCKET}/${folder}"

	backup_globals || failed+=("globals")
	for db in "${databases[@]}"; do
		log "dumping ${db}"
		backup_database "$db" "${folder}/${DUMPPREFIX}_${db}.${stamp}.dmp.gz" || {
			log "ERROR backup of ${db} failed" >&2
			failed+=("$db")
		}
	done

	((${#failed[@]} == 0)) || die "backup failed for: ${failed[*]}"
	log "backup finished, ${#databases[@]} database(s) stored"
}

restore() {
	require PGHOST PGUSER PGPASSWORD BUCKET S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
	local key="${1:-}" target="${2:-}" replace="${3:-}" exists
	[[ -n "$key" && -n "$target" ]] || die "usage: restore <object key> <target database> [--replace]"
	[[ -z "$replace" || "$replace" == "--replace" ]] || die "unknown option ${replace}"
	wait_for_database

	# Fetch and check the dump before anything in the database is touched
	local file="${WORK_DIR}/restore.dmp"
	s3 get --force "s3://${BUCKET}/${key}" "${file}.gz" || die "could not download ${key}"
	gzip --decompress --force "${file}.gz" || die "${key} is not a valid gzip file"
	pg_restore --list "$file" >/dev/null || die "${key} is not a valid dump"

	exists=$(psql --no-password --no-psqlrc --dbname=postgres --tuples-only --no-align \
		--set=target="$target" <<<"SELECT 1 FROM pg_database WHERE datname = :'target'") ||
		die "could not look up ${target}"
	if [[ -n "$exists" ]]; then
		[[ "$replace" == "--replace" ]] || die "database ${target} exists; add --replace to drop it first"
		log "dropping ${target}"
		dropdb --no-password --force "$target" || die "could not drop ${target}"
	fi
	createdb --no-password --template=template0 "$target" || die "could not create ${target}"
	pg_restore --no-password --exit-on-error --jobs="${RESTORE_JOBS:-4}" \
		--dbname="dbname='${target//\'/\\\'}'" "$file" || die "restore into ${target} failed"
	rm -f "$file"
	log "restored ${key} into ${target}"
}

case "${1:-backup}" in
backup) backup ;;
list)
	require BUCKET S3_ENDPOINT AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
	s3 ls --recursive --human-readable-sizes "s3://${BUCKET}/${2:-}"
	;;
restore)
	shift
	restore "$@"
	;;
*) die "unknown command $1 (backup, list, restore)" ;;
esac
