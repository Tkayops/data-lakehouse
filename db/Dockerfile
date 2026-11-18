# Warehouse image: PostgreSQL 18 plus Barman Cloud, the backup tool CloudNativePG uses in production, pgAudit for
# auditing direct database sessions, and a start-up wrapper that turns TLS on when certificates are mounted.
FROM postgres:18.6
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends barman-cli-cloud python3-boto3 postgresql-18-pgaudit \
 && rm -rf /var/lib/apt/lists/*
COPY backup/ /opt/hdw-backup/
COPY hdw-entrypoint.sh replica-entrypoint.sh /usr/local/bin/
COPY pg_hba.conf /etc/hdw/pg_hba.conf
ENTRYPOINT ["hdw-entrypoint.sh"]
CMD ["postgres"]
