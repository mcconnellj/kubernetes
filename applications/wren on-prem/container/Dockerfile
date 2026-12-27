# Image for the in-cluster Wren UI + voice control daemon.
#
# Build from the application directory so src/ and files/ are in context:
#   docker build -f container/Dockerfile -t ghcr.io/global-cloudwork/wren-platform:0.2.0 .
#   docker push ghcr.io/global-cloudwork/wren-platform:0.2.0
#
# The Deployment mounts index.html, the stylesheets and control_server.py from
# the wren-config ConfigMap over these image copies, so UI/server changes do
# not require an image rebuild. The image only needs Python + aiohttp and the
# non-root user that the hardened securityContext expects.
FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

COPY src/requirements.txt ./requirements.txt
RUN pip install --upgrade pip && pip install -r requirements.txt

COPY src/control_server.py ./control_server.py
COPY files/index.html files/styles.css files/blocks.css files/voice-panel.css ./

# The Deployment runs as UID 1000 with a read-only root filesystem.
RUN useradd -u 1000 -m -s /usr/sbin/nologin wren

USER 1000
EXPOSE 8787

CMD ["python", "control_server.py"]
