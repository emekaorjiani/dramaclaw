# Codex runtime pin — the single source of truth for every image that ships the
# credential-safe Codex App Server. The fork includes per-turn credential
# redaction and Responses authentication; the old 0.149 patch is historical.
# Share the Claymore Piko build that preserves tool-output image dimensions.
# Pin the fork commit, upstream version and multi-arch index together.
# This published index provides native linux/amd64 and linux/arm64 binaries.
ARG CODEX_REF="926a8f2ee9aa122eb0673928aca9a952e06e0239"
ARG CODEX_VERSION="0.162.0"
ARG CODEX_RUNTIME_IMAGE="docker.io/claymorelab/codex-dramaclaw:926a8f2@sha256:beb8072115732875203336ad8f7472697e0580bc22f33ef665e5c07f6901e280"

FROM rust:1.95-bookworm AS vtracer-builder
RUN cargo install --locked --version 1.0.0-alpha.3 vtracer-cli

# Node for the vendored OpenFilm Studio (the "Video Compositing & Editing" editor). The distro's node is
# older than the vendored server expects; the binary is copied into the final image.
FROM node:22-bookworm-slim AS node-runtime

# Cache canvas dependencies separately and build only the server worker inputs.
FROM node:22-bookworm-slim AS canvas-core-build
WORKDIR /canvas-core
RUN corepack enable
COPY frontend/package.json frontend/pnpm-lock.yaml frontend/pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile
COPY frontend/tsconfig*.json frontend/vite.canvas-server.config.ts ./
COPY frontend/src ./src
COPY frontend/public/locales ./public/locales
RUN pnpm run build:canvas-server

# Studio's one runtime dependency (playwright-core), installed from the vendored lockfile so
# the version and integrity hash match what was tested. npm is not needed at runtime.
FROM node:22-bookworm-slim AS openfilm-deps
WORKDIR /openfilm
COPY vendor/openfilm/package.json vendor/openfilm/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts

FROM ${CODEX_RUNTIME_IMAGE} AS codex-runtime

FROM python:3.12-slim
ARG CODEX_REF
ARG CODEX_VERSION
ARG TARGETARCH
COPY --from=vtracer-builder /usr/local/cargo/bin/vtracer /usr/local/bin/vtracer
COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node

# The project uses uv end-to-end (matching the host). The Dockerfile also uses uv so that uv.lock version pinning +
# [[tool.uv.dependency-metadata]] overrides (da2's torch==2.5.0 conflict, sharp's gsplat)
# take effect — pip ignores these overrides and fails the build when resolving da2/world dependency conflicts.
RUN pip install --no-cache-dir uv

ENV ST_EDITION=ce \
    ST_CONTROL_PLANE_DSN= \
    ST_REDIS_URL= \
    ST_CELERY_BROKER_URL= \
    ST_CELERY_RESULT_BACKEND= \
    NOVELVIDEO_DATA_ROOT=/data \
    PYTHONUNBUFFERED=1 \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PROJECT_ENVIRONMENT=/app/.venv \
    DRAMACLAW_CHAT_BACKEND=codex \
    CODEX_BIN=/usr/local/bin/codex-dramaclaw \
    PLAYWRIGHT_BROWSERS_PATH=/ms-playwright

COPY --from=codex-runtime /codex /usr/local/bin/codex-dramaclaw
COPY --from=codex-runtime /codex-runtime.sha /opt/codex-runtime.sha
COPY --from=codex-runtime /codex-runtime.json /opt/codex-runtime.json

# Keep the media tools and OS sandbox dependencies independently of the chat
# runtime. Retiring Hermes must not weaken the application's sandbox boundary.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg bubblewrap \
    && rm -rf /var/lib/apt/lists/*

# deploy/codex/ is copied again, in full, further down as part of the
# application source (COPY deploy ./deploy); this narrow copy only makes the
# verifier available here, before WORKDIR /app, for the identity check below.
COPY deploy/codex/ /tmp/codex-bom/

# Fail the build (not the container's preflight an hour later) if the prebuilt
# runtime has the wrong fork commit, version, architecture or binary hash.
# Also execute it to catch loader/shared-library failures on the target platform.
RUN set -eux; \
    python3 /tmp/codex-bom/verify_runtime.py \
    --ref "${CODEX_REF}" --version "${CODEX_VERSION}" --arch "${TARGETARCH}"; \
    test "$(codex-dramaclaw --version)" = "codex-cli ${CODEX_VERSION}"

WORKDIR /app

# OpenFilm Studio (the "Video Compositing & Editing" editor) runs from this tree at request time: the Python
# backend spawns scripts/openfilm_studio/run.mjs with the vendored server and patched UI.
# node_modules comes from the lockfile stage, never from the build context.
COPY --from=openfilm-deps /openfilm/node_modules ./vendor/openfilm/node_modules

# Chromium draws the editor's thumbnails, covers and exports; --with-deps installs its shared
# libraries. The headless shell carries no fonts, so CJK titles and subtitles need Noto.
# PLAYWRIGHT_BROWSERS_PATH is in studio.py's env passthrough; without that the spawned Studio
# would look under $HOME/.cache and silently fall back to a system Chrome this image lacks.
# Kept before the vendor tree so a re-vendored UI does not re-download the browser.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends fonts-noto-cjk; \
    node vendor/openfilm/node_modules/playwright-core/cli.js install --with-deps --only-shell chromium; \
    rm -rf /var/lib/apt/lists/*

COPY vendor/openfilm ./vendor/openfilm
COPY scripts/openfilm_studio ./scripts/openfilm_studio

# Fail the build, not the feature: starts Chromium, boots the vendored Studio and checks that
# the served index loads Dramaclaw's patched chunk.
RUN node scripts/openfilm_studio/smoke.mjs

COPY pyproject.toml uv.lock README.md ./
# Per REUSE conventions, full license texts reside only in LICENSES/ (referenced by pyproject license-files);
# hatchling requires this directory in the build context when building the wheel.
COPY LICENSES ./LICENSES
COPY NOTICE ./NOTICE
COPY src ./src
COPY .hermes ./.hermes
COPY deploy ./deploy

# Place the worker bundle where the editable Python package resolves it.
COPY --from=canvas-core-build /canvas-core/dist-canvas-server /app/frontend/dist-canvas-server

# Preserve the reviewed OS sandbox executable for the target architecture.
# This loader check does not replace runtime isolation and credential gates.
RUN set -eux; \
    sbx="deploy/sandbox/linux-${TARGETARCH}/codex-linux-sandbox"; \
    test -x "$sbx" || { echo "no vendored codex-linux-sandbox for TARGETARCH='${TARGETARCH}'" >&2; exit 1; }; \
    install -m 0755 "$sbx" /usr/local/bin/codex-linux-sandbox; \
    command -v bwrap; \
    codex-linux-sandbox --help >/dev/null

# Asset integrity fallback check (equivalent to the original wheel check): login media must be included with src (.dockerignore whitelists them via !).
RUN test -f src/novelvideo/assets/login_bgm.mp3 \
    && test -f src/novelvideo/assets/login_bg_v1.mp4 \
    && test -f src/novelvideo/assets/login_bg_v2.mp4 \
    && test -f src/novelvideo/assets/login_bg_v3.mp4

# Optional 3DGS/SHARP "world" feature. Slim image by default. When INSTALL_WORLD=1:
#   - node + @playcanvas/splat-transform (PLY->SOG, MIT) installed to PATH
#   - uv sync --extra world (torch/sharp@apple/ml-sharp/da2/...; removes gsplat via uv override
#     + resolves da2 torch conflicts, matching `uv sync --extra world` on the host)
# Model weights are not baked into the image: downloaded automatically to a writable volume at runtime (Apple research license; never redistribute).
# Note: Slim base is CPU-only; GPU acceleration requires a CUDA base + nvidia runtime.
ARG INSTALL_WORLD=0
# The SDK declares its stock runtime as a dependency. Remove that unused
# binary so an operator cannot bypass CODEX_BIN and re-enable metadata logs.
# uv.lock contains the pinned Codex Python SDK as a Git source. Keep git in
# this build layer only; it is not needed by the running application.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends git; \
    if [ "$INSTALL_WORLD" = "1" ]; then \
    apt-get install -y --no-install-recommends nodejs npm; \
    npm install -g @playcanvas/splat-transform; \
    uv sync --frozen --no-dev --extra world \
    --no-install-package openai-codex-cli-bin; \
    else \
    uv sync --frozen --no-dev \
    --no-install-package openai-codex-cli-bin; \
    fi; \
    /app/.venv/bin/python -m novelvideo.ladybug_json_extension; \
    mkdir -p /data; \
    apt-get purge -y git; \
    apt-get autoremove -y; \
    rm -rf /var/lib/apt/lists/*

# Fail the build if the default canvas worker pool cannot start in the image.
RUN /app/.venv/bin/python -c "from novelvideo.freezone.canvas_core_pool import get_canvas_core_pool; pool = get_canvas_core_pool(); pool.warm(); pool.close()"

ENV PATH="/app/.venv/bin:/usr/local/bin:$PATH"

# The retired Hermes runtime must not reappear through a dependency or layer.
RUN ! command -v hermes \
    && test ! -e /opt/hermes-agent \
    && /app/.venv/bin/python -c "import importlib.util; assert importlib.util.find_spec('hermes_cli') is None; assert importlib.util.find_spec('acp_adapter') is None"

EXPOSE 8780
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 CMD python -c "import sys, urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8780/api/v1/config', timeout=2).status == 200 else 1)"

CMD ["novelvideo", "api", "--host", "0.0.0.0", "--port", "8780"]
