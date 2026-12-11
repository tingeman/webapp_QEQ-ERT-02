# Base image: python 3.13.18-slim, pinned by digest (index digest, multi-arch), the same as
# webapp_nuki and webapp_alive. build_image.sh builds without --build-arg, so this default is
# what releases use. It must equal QEQ_PYTHON_IMAGE in compose.pins.env (tests/run.sh checks
# that). To update: docker buildx imagetools inspect python:3.13-slim, change both, then
# recompile the lock file with scripts/compile_lock.py (see README.md, "Release").
ARG PYTHON_IMAGE=python:3.13.18-slim@sha256:e48f59cdba69a3cbd9ed2cf0f348d90d45a8d350d98134cf1070bc106ee9ed90
FROM ${PYTHON_IMAGE}

ENV DASH_DEBUG_MODE=False

# The plotly user and group, uid/gid 30000 (owner of the data folder on the host). No sudo.
# /web_data holds the processed station data that the app reads at start (the paths are in
# app/.env.${APP_ENV}; see README.md). In production it is a bind mount; the app only reads
# it. The folder in the image is the mount point.
ARG USER_UID=30000
RUN groupadd --gid "$USER_UID" plotly \
    && useradd --uid "$USER_UID" --gid "$USER_UID" --no-create-home --shell /usr/sbin/nologin plotly \
    && mkdir -p /web_data \
    && chown "$USER_UID:$USER_UID" /web_data

# The python packages from the hash lock (written by scripts/compile_lock.py from
# app/requirements.in). Before COPY ./app, so a code change does not reinstall packages.
COPY ./app/requirements.txt ./requirements.txt
RUN set -ex && \
    pip install --no-cache-dir --require-hashes -r ./requirements.txt

# The app, including the tracked app/.env.* files (processing settings, no secrets); config.py
# loads app/.env.${APP_ENV} (production unless APP_ENV says otherwise).
USER plotly
WORKDIR /var/www/app
COPY --chown=plotly:plotly ./app /var/www/app/

EXPOSE 8050
# The home page, checked with the image's own python (the image has no curl). The app reads
# its data files from /web_data when gunicorn loads it, before it answers; gunicorn kills a
# worker that has not booted within its 30 s timeout, so a slow first read on the CIFS share
# may need a second boot: hence the start period of 120 s. --start-interval makes a fresh
# container healthy within seconds of gunicorn being ready (docker compose up --wait).
HEALTHCHECK --interval=30s --timeout=10s --start-period=120s --start-interval=2s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8050/app/qeq-ert-02/', timeout=8)"]
# gunicorn settings as before (defaults: 1 sync worker, 30 s timeout); no --reload.
CMD ["gunicorn", "-b", "0.0.0.0:8050", "index:server"]
