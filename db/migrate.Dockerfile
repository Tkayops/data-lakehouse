# The migrations as an image, for Kubernetes (deploy/kubernetes: Job hdw-migrate). Compose mounts the same files
# into postgres:18.6 instead. Build from the repository root:
#   docker build -f db/migrate.Dockerfile -t <registry>/hdw/migrate:<version> db
FROM postgres:18.6
COPY migrate.sh /db/migrate.sh
COPY migrations/ /db/migrations/
USER postgres
ENTRYPOINT ["/bin/sh", "/db/migrate.sh"]
