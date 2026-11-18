# Kafka with the Alpine security updates applied (image scan, 18 Nov 2026): 4.4.0 is the newest release at least two
# weeks old, and its base still has Brotli 1.2.0 (critical finding fixed in 1.2.1).
FROM apache/kafka:4.4.0
USER root
RUN apk upgrade --no-cache
USER appuser
