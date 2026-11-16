# Warehouse image: PostgreSQL 18 plus Barman Cloud, the backup tool CloudNativePG uses in production.
FROM postgres:18.6
RUN apt-get update \
 && apt-get install -y --no-install-recommends barman-cli-cloud python3-boto3 \
 && rm -rf /var/lib/apt/lists/*
COPY backup/ /opt/hdw-backup/
