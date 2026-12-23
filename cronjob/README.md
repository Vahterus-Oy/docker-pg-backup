# pg-backup as a job

A small image that makes one logical backup of every database on a PostgreSQL
server, uploads it to S3-compatible storage and exits. The scheduler (for
example a Kubernetes CronJob) decides when it runs and sees whether it worked.

Compared with the image in the root of this repository it has no cron, does not
run as root, works on a read-only root filesystem and never writes a credential
to disk. It only does S3; table dumps, encryption and local cleanup are not
included. Object names are the same, so old backups can be restored with it:

    <BUCKET>/globals.sql
    <BUCKET>/<YYYY>/<Month>/<DUMPPREFIX>_<database>.<DD-Month-YYYY-HH-MM>.dmp.gz

## Commands

| Command | What it does |
| --- | --- |
| `backup` (default) | Roles to `globals.sql`, then every database except `postgres` and the templates. The list is read on every run. |
| `list [YYYY/Month]` | Lists the stored objects. |
| `restore <object key> <database> [--replace]` | Downloads and checks a dump, then restores it into a new database. Refuses if the database exists, unless `--replace` is given. |

Each dump is written to `/work` and checked before it is uploaded. If one
database fails, the others are still backed up and the exit code is 1.

## Settings

| Variable | Default | |
| --- | --- | --- |
| `PGHOST`, `PGUSER`, `PGPASSWORD` | required | read by the PostgreSQL tools |
| `PGPORT` | `5432` | |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | required | read by s3cmd |
| `S3_ENDPOINT` | required | host name, without `https://` |
| `BUCKET` | required | must exist |
| `S3_REGION`, `S3_USE_HTTPS` | `auto`, `True` | |
| `DUMPPREFIX` | `PG` | first part of the object name |
| `CONNECT_TIMEOUT_SECONDS` | `120` | how long to wait for the server |
| `RESTORE_JOBS` | `4` | parallel jobs for `restore` |

`/work` must be writable for user 10001 and hold the largest dump about twice.

## Build and test

    ./test.sh                      # builds, then tests against PostgreSQL and an S3 server in Docker
    docker buildx build --platform linux/amd64 --tag <registry>/pg-backup:<version> --push .
