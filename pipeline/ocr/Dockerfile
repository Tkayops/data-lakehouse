# OCR worker for scanned paper (pipeline/ocr/ocr.py): Tesseract 5 for the text and its word confidence, Poppler to
# turn PDF pages into images (and to read PDFs that already carry text).
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends tesseract-ocr tesseract-ocr-eng poppler-utils \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY ocr.py review.py ./
RUN useradd --system --uid 10003 ocr
USER ocr
CMD ["python", "ocr.py"]
