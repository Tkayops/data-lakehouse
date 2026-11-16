# FHIR conformance check: the official HL7 validator (HAPI) plus a small exporter that reuses the API's mappers.
FROM eclipse-temurin:21-jre
ARG VALIDATOR_VERSION=7.0.2
RUN apt-get update && apt-get install -y --no-install-recommends python3 python3-psycopg2 curl \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL -o /opt/validator_cli.jar \
      https://github.com/hapifhir/org.hl7.fhir.core/releases/download/${VALIDATOR_VERSION}/validator_cli.jar \
 && useradd --create-home --uid 10003 validator
USER validator
# Cache the FHIR R4 core package at build time, so validation runs offline.
RUN echo '{"resourceType":"Patient","id":"warmup"}' > /tmp/warmup.json \
 && java -Xmx768m -jar /opt/validator_cli.jar /tmp/warmup.json -version 4.0.1 -tx n/a > /dev/null \
 && rm /tmp/warmup.json
COPY run.py /opt/run.py
ENV PYTHONPATH=/srv
ENTRYPOINT ["python3", "/opt/run.py"]
