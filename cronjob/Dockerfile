# Runs one backup and exits: no cron, no server, no root. See README.md.
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

ARG POSTGRES_MAJOR_VERSION=18

RUN set -eux; \
	apt-get update; \
	apt-get install -y --no-install-recommends ca-certificates postgresql-common; \
	/usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y; \
	apt-get install -y --no-install-recommends "postgresql-client-${POSTGRES_MAJOR_VERSION}" s3cmd; \
	apt-get purge -y --auto-remove postgresql-common; \
	rm -rf /var/lib/apt/lists/* /var/cache/apt/* /var/log/*; \
	groupadd --gid 10001 backup-job; \
	useradd --uid 10001 --gid 10001 --no-create-home --home-dir /work --shell /usr/sbin/nologin backup-job; \
	install -d -o 10001 -g 10001 -m 0700 /work; \
	find / -xdev -perm /6000 -type f -exec chmod a-s {} +

COPY s3cfg /etc/pg-backup/s3cfg
COPY --chmod=0755 pg-backup.sh /usr/local/bin/pg-backup

# The real binaries first; /usr/bin holds Debian's Perl wrappers for them
ENV PATH="/usr/lib/postgresql/${POSTGRES_MAJOR_VERSION}/bin:/usr/local/bin:/usr/bin:/bin" \
	HOME=/work \
	LC_ALL=C.UTF-8 \
	TZ=UTC \
	PYTHONDONTWRITEBYTECODE=1 \
	S3_REGION=auto \
	S3_USE_HTTPS=True

USER 10001:10001
WORKDIR /work
ENTRYPOINT ["/usr/local/bin/pg-backup"]
CMD ["backup"]
