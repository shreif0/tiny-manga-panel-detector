# Build from repo root after placing models/ and daemon/build/panel_daemon_x86_64:
#   docker build -f demo/Dockerfile -t tiny-manga-panel-detector .
#   docker run -p 7860:7860 tiny-manga-panel-detector
FROM python:3.12-slim

RUN useradd -m -u 1000 user
WORKDIR /app

COPY demo/requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt

COPY daemon/build/panel_daemon_x86_64 /app/bin/panel_daemon_x86_64
COPY models/ /app/models/
COPY reading_order/ /app/reading_order/
COPY demo/ /app/demo/

RUN chmod +x /app/bin/panel_daemon_x86_64 && chown -R user:user /app
USER user

ENV DAEMON_BIN=/app/bin/panel_daemon_x86_64
ENV MODEL_DIR=/app/models
ENV DEMO_HOST=0.0.0.0
ENV DEMO_PORT=7860

EXPOSE 7860
CMD ["python3", "/app/demo/app.py"]
