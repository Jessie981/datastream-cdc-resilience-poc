FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app/ app/
COPY main.py .

# 非 root 執行
RUN useradd --create-home appuser
USER appuser

# 單一 worker：Scheduler 每次只打一個請求，避免同時兩輪檢查重複 resume
CMD exec gunicorn --bind :$PORT --workers 1 --threads 2 --timeout 300 main:app
