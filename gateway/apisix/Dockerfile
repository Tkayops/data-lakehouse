# APISIX gateway with the Debian security updates applied (image scan, 17 Nov 2026): 3.19.0 is the newest release
# at least two weeks old, and its base packages (perl) have fixes the published image lacks.
FROM apache/apisix:3.19.0-debian
USER root
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/*
USER apisix
