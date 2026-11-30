# Web front end + RAG API. Built on the VM by startup.sh (docker compose build web).
FROM python:3.12-slim
WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .
COPY static static
ENV PORT=8080
EXPOSE 8080
# One worker + threads keeps the Prometheus counters in a single process.
# --timeout covers slow CPU inference.
CMD gunicorn -b 0.0.0.0:${PORT} -w 1 --threads 8 --timeout 200 app:app
