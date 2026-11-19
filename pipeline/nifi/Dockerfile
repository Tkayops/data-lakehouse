# Apache NiFi for sources that cannot do change capture (migration 031). The stock image, plus:
#  - the PostgreSQL JDBC driver, pinned by checksum (Maven Central publishes only a SHA-1; this SHA-256 was taken from
#    the file whose SHA-1 matched it)
#  - the OS packages' security fixes (apt-get upgrade)
#  - hdw-start.sh: serves HTTPS with the certificate from scripts/make-certs.sh (certs/nifi, PEM) instead of a
#    self-signed one, then runs the stock start script
FROM apache/nifi:2.12.0
ADD --chown=nifi:nifi --checksum=sha256:73914527305a40cce504b0d3d90b23caf565136912d607ae8ae7c5895512332c \
    https://repo1.maven.org/maven2/org/postgresql/postgresql/42.7.14/postgresql-42.7.14.jar /opt/nifi/drivers/postgresql.jar
USER root
# OS security fixes the base image does not have yet (docs/image-scan.md).
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /opt/nifi/nifi-current/flow && chown nifi:nifi /opt/nifi/nifi-current/flow
USER nifi
COPY --chmod=755 hdw-start.sh /opt/nifi/scripts/hdw-start.sh
ENTRYPOINT ["/opt/nifi/scripts/hdw-start.sh"]
