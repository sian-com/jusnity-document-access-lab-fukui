FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py .
COPY seed_docs ./seed_docs
# 書類の保存先（非公開領域）。名前付きボリュームの初回作成時にこの所有者・権限が引き継がれる
RUN mkdir -p /srv/portal_private/documents \
    && chown -R appuser:appuser /srv/portal_private \
    && chmod 700 /srv/portal_private/documents \
    && chown -R root:root /app && chmod -R a-w /app

USER appuser
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
