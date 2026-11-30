###########
# STAGE 1 #
# Vue build
###########
FROM node:lts-alpine AS frontend-build

WORKDIR /app
COPY frontend/package*.json frontend/.npmrc ./
RUN npm ci
COPY frontend/ .
RUN npm run build

###########
# STAGE 2 #
# Python wheels
###########
FROM python:3.11-slim-bookworm AS backend-builder

WORKDIR /usr/src/app

ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1

RUN apt-get update && apt-get install -y --no-install-recommends gcc

RUN pip install --upgrade pip setuptools wheel
RUN pip install flake8==6.0.0
COPY backend/ /usr/src/app/
# --extend-ignore, NOT --ignore. `--ignore` REPLACES flake8's default ignore
# list, which silently re-enables W503, W504 and E203 -- rules that contradict
# each other and that ruff, the linter this project actually uses everywhere
# else, deliberately does not raise. The result was a build that failed on
# formatting ruff had just approved, and only in the image: no CI job runs
# flake8, so the PR was green and the post-merge Docker build was not.
RUN flake8 --extend-ignore=E501,F401 ./backend

COPY backend/requirements.txt .
RUN pip wheel --no-cache-dir --no-deps --wheel-dir /usr/src/app/wheels -r requirements.txt

###########
# STAGE 3 #
# Final single-container image
###########
FROM python:3.11-slim-bookworm

LABEL maintainer="John Adams"
# Stamped by scripts/update-version.sh during the semantic-release prepare step.
# The single-container consolidation replaced backend/Dockerfile and
# frontend/Dockerfile, each of which carried this label, and it was never
# re-added here -- so published images have carried no version label since.
LABEL version="1.5.3-alpha.1"

# Install nginx, supervisord, and runtime deps.
# `apt-get upgrade` takes Debian's security updates for packages already in the
# base. The base image lags oldstable-security by days: on 2026-11-29 the newest
# python:3.11-slim-bookworm still shipped vulnerable libpam, libzstd1, zlib1g,
# openssl, expat, brotli and apt, which failed the PR scan.
RUN apt-get update && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends \
    nginx \
    supervisor \
    netcat-openbsd \
    postgresql-client \
    redis-server \
    curl \
    && rm -rf /var/lib/apt/lists/*

# App directory
ENV HOME=/home/app
ENV APP_HOME=/home/app/web
RUN mkdir -p $APP_HOME/staticfiles $APP_HOME/mediafiles $APP_HOME/data
WORKDIR $APP_HOME

# Python dependencies
COPY --from=backend-builder /usr/src/app/wheels /wheels
COPY --from=backend-builder /usr/src/app/requirements.txt .
# pip is uninstalled once the wheels are in: nothing runs it at runtime, and
# its vendored msgpack/urllib3/pkg_resources (listed in pip/_vendor/bom.cdx.json)
# carry fixable CVEs that the security scan reports even on the newest pip.
RUN pip install --upgrade pip setuptools wheel && pip install --no-cache /wheels/* \
    && pip uninstall -y pip

# Vue static files
COPY --from=frontend-build /app/dist /usr/share/nginx/html

# Backend app
COPY backend/logos/logov2.png $APP_HOME/staticfiles/logov2.png
COPY backend/logos/favicon.ico $APP_HOME/staticfiles/favicon.ico
COPY backend/ $APP_HOME/

# Scripts
RUN sed -i 's/\r$//g' $APP_HOME/entrypoint.sh && chmod +x $APP_HOME/entrypoint.sh
RUN sed -i 's/\r$//g' $APP_HOME/start.app.sh && chmod +x $APP_HOME/start.app.sh
RUN sed -i 's/\r$//g' $APP_HOME/start-redis.sh && chmod +x $APP_HOME/start-redis.sh

# Nginx config
COPY nginx/app.conf /etc/nginx/conf.d/default.conf
RUN rm -f /etc/nginx/sites-enabled/default

# Supervisord config
COPY supervisord.conf /etc/supervisor/conf.d/supervisord.conf

EXPOSE 80

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD curl -f http://localhost/api/v2/version/list || exit 1

ENTRYPOINT ["/home/app/web/entrypoint.sh"]
CMD ["/home/app/web/start.app.sh"]
