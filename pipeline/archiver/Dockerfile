FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1
WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY archiver.py lakehouse.py retention.py sealing.py verify.py ./
RUN useradd --system --uid 10002 archiver
USER archiver
CMD ["python", "archiver.py"]
