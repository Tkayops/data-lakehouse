# SIMBIS loader (pipeline/simbis/loader.py): reads the SIMBIS patient master from a restored MariaDB and lands it in
# the warehouse's staging area. Pure-Python MySQL driver, so no system packages beyond the base image.
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/*
WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY loader.py ./
RUN useradd --system --uid 10004 simbis
USER simbis
ENTRYPOINT ["python", "loader.py"]
