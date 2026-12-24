FROM metacubex/mihomo:v1.19.36 AS mihomo
FROM python:3.12-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir segno==1.6.6
COPY --from=mihomo /mihomo /usr/local/bin/mihomo
WORKDIR /app
COPY manager.py cf-worker.js /app/
ENV DATA_DIR=/data TZ=Asia/Shanghai PYTHONUNBUFFERED=1
EXPOSE 8080
CMD ["python3", "/app/manager.py"]
