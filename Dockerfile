# syntax=docker/dockerfile:1.10
# Base images are pinned by digest as well as tag: a tag can be moved, a
# digest cannot. Dependabot (docker) updates both together; the weekly
# Release run refreshes the dhi.io digests itself (see release.yml).
#
# Python comes from Docker Hardened Images (dhi.io; free, but pulling needs
# `docker login dhi.io` with a Docker Hub account). The build and docs stages
# use the -dev variant (shell, apt); the runtime has neither. Both put Python
# in /usr, so the virtualenv built here runs unchanged in the runtime.
FROM ghcr.io/astral-sh/uv:0.13.13@sha256:b22461f453ec935bce4a4c3f81f6a0b108868936a28d19ba268187a561bb27af AS uv
FROM rust:1.100-slim-trixie@sha256:391b75c3f92c9be38199a8c5b93a4e05394f1b33e288aac99f327706f918a578 AS rust

# ---------------------------------------------------------------------------
# Build: locked Python dependencies, then the native Rust extension, then the
# project. Each step is its own layer: Python-only changes do not recompile Rust.
# ---------------------------------------------------------------------------
FROM dhi.io/python:3.14-debian13-dev@sha256:6c2af1353f6bd40ca3f1fb07edd7bf95ce2c2bdaa87ea4de5cff61a9cd4d6c23 AS build
COPY --from=uv /uv /usr/local/bin/uv
COPY --from=rust /usr/local/cargo /usr/local/cargo
COPY --from=rust /usr/local/rustup /usr/local/rustup
# BoringSSL (btls-sys, under wreq) is C/C++ built with cmake; bindgen needs
# libclang, and the crate applies its patches with git. Build stage only.
# Not pinned (DL3008): Debian replaces versions with every security update,
# so a pin breaks the build.
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
        gcc g++ libc6-dev make cmake clang libclang-dev git \
    && rm -rf /var/lib/apt/lists/*

ENV PATH="/usr/local/cargo/bin:${PATH}" \
    RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    CARGO_TARGET_DIR=/cargo-target \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/app/.venv

WORKDIR /src
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    --mount=type=bind,source=rust/telegram-me-native/pyproject.toml,target=rust/telegram-me-native/pyproject.toml \
    uv sync --locked --no-dev --no-install-workspace

COPY pyproject.toml uv.lock README.md LICENSE NOTICE ./
COPY rust ./rust
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/cargo-target \
    uv sync --locked --no-dev --no-editable --no-install-project

COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --locked --no-dev --no-editable

# ---------------------------------------------------------------------------
# Docs: the documentation site, built for the /docs/ prefix the app serves it
# under (scripts/build_docs.py). Its own stage: no Rust, and a docs change
# rebuilds only this.
# ---------------------------------------------------------------------------
FROM dhi.io/python:3.14-debian13-dev@sha256:6c2af1353f6bd40ca3f1fb07edd7bf95ce2c2bdaa87ea4de5cff61a9cd4d6c23 AS docs
COPY --from=uv /uv /usr/local/bin/uv
ENV UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/docs-venv \
    PATH="/docs-venv/bin:${PATH}"
WORKDIR /src
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    --mount=type=bind,source=rust/telegram-me-native/pyproject.toml,target=rust/telegram-me-native/pyproject.toml \
    uv sync --locked --only-group docs --no-install-workspace
COPY zensical.toml zensical.es.toml zensical.ru.toml CHANGELOG.md ./
COPY overrides ./overrides
COPY docs ./docs
COPY tests/snapshots/graphql/schema.graphql ./tests/snapshots/graphql/
COPY scripts/build_docs.py ./scripts/
RUN python scripts/build_docs.py --out site-instance

# ---------------------------------------------------------------------------
# Runtime: the virtualenv, the docs and an unprivileged user on a hardened
# Python image: no shell, no package manager, no perl or util-linux, so
# nothing here can run a RUN step. Security fixes arrive as new base digests.
# ---------------------------------------------------------------------------
FROM dhi.io/python:3.14-debian13@sha256:b1b0ac67beb776b470bbd163b2b686753f0ebeefe395f29aaed584fb1c270659 AS runtime

ARG VERSION=dev
ARG REVISION=unknown
LABEL org.opencontainers.image.title="telegram-me" \
      org.opencontainers.image.description="REST API for public Telegram channels" \
      org.opencontainers.image.source="https://github.com/koval01/telegram-me" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}"

# The base's pip, setuptools and wheel serve the system Python, and the app
# runs from its own virtualenv. Scanners still report what they carry (pip
# vendors setuptools 70.3.0), so they go; the base has no shell, the script
# runs on its Python. Root for this step only: the app's USER comes below.
USER 0
RUN --mount=type=bind,source=scripts/remove_debian_packages.py,target=/tmp/remove_debian_packages.py \
    ["/usr/bin/python3.14", "-I", "-B", "/tmp/remove_debian_packages.py", \
     "python3-pip", "python3-pip-whl", "python3-setuptools", "python3-setuptools-whl", \
     "python3-wheel", "python3-wheel-whl"]

COPY --from=build --chown=root:root /app/.venv /app/.venv
COPY --from=docs --chown=root:root /src/site-instance /app/docs

ENV PATH="/app/.venv/bin:${PATH}" \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=3000 \
    DOCS_SITE_DIR=/app/docs

WORKDIR /app
# Numeric, so the runtime can tell it is not root without /etc/passwd
# (Kubernetes runAsNonRoot). The same uid as before the hardened base, so
# volumes and policies written for it keep working.
USER 10001:10001
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=3s --start-period=30s --start-interval=2s --retries=3 \
    CMD ["python", "-c", "import os, urllib.request as r; r.urlopen(f\"http://127.0.0.1:{os.environ.get('PORT', '3000')}/healthz\", timeout=2)"]

STOPSIGNAL SIGTERM
ENTRYPOINT ["telegram-me"]
CMD ["serve"]
