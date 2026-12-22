# syntax=docker/dockerfile:1

# CloudForge frontend: production image.
#
#   docker build -t cloudforge-frontend:<version> frontend
#   docker build --target test frontend          # lint + unit tests in CI
#   docker run -p 8080:8080 -e CLOUDFORGE_BACKEND_URL=http://cloudforge-backend:8080 cloudforge-frontend:<version>
#
# Stages: deps (npm ci, cached) → build (typecheck + Vite) → test (optional) → runtime (NGINX, static files only).
# Base images are pinned by version AND digest for reproducible builds. They are written out in each
# FROM line, not through ARGs, so Dependabot can update the tag and digest together.

# ---- dependencies --------------------------------------------------------------------------------
FROM node:22.24.0-alpine3.24@sha256:c61d3350ca158f233d0089b94230c2225bbad04cf25d7c7b9f7dd1a113ff8a75 AS deps
WORKDIR /app
ENV CI=true
# Manifests first: this layer is reused until package.json or the lockfile changes.
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --no-audit --no-fund

# ---- build ---------------------------------------------------------------------------------------
FROM deps AS build
# Public, compiled into the bundle at build time (Vite inlines VITE_* variables). Never a secret.
ARG VITE_API_BASE_URL=/api
ENV VITE_API_BASE_URL=${VITE_API_BASE_URL}
COPY . .
# `npm run build` = strict typecheck + production build. Source maps are produced for error
# tracking uploads but not shipped to browsers.
RUN npm run build \
 && find dist -name '*.map' -delete

# ---- test (optional target, not part of the runtime image) ------------------------------------
FROM build AS test
RUN npm run lint && npm run test:run

# ---- runtime -------------------------------------------------------------------------------------
FROM nginxinc/nginx-unprivileged:1.31.7-alpine3.24@sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e AS runtime

ARG VERSION=dev
ARG REVISION=unknown
LABEL org.opencontainers.image.title="cloudforge-frontend" \
      org.opencontainers.image.description="CloudForge web console (React SPA served by NGINX)" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}"

# Base images are rebuilt only every few weeks; apply OS security fixes released since then. The
# CI image scan (Trivy) fails the build on fixable HIGH/CRITICAL packages, so this keeps it green
# between base-image updates.
USER root
RUN apk upgrade --no-cache \
 && chown 101:101 /tmp \
 && chmod 1777 /tmp

# Config and site files belong to root and are read-only for the nginx user (uid 101) that runs
# the server: a compromised worker can't rewrite the app it serves.
COPY docker/nginx.conf /etc/nginx/nginx.conf
COPY docker/security-headers.conf /etc/nginx/snippets/security-headers.conf
COPY docker/default.conf.template /etc/nginx/templates/nginx/default.conf.template
COPY --from=build /app/dist /usr/share/nginx/html
# /version.json names the commit this image was built from, so a deployment can prove which version
# answered (nginx serves a missing file as index.html with 200, so callers must parse it as JSON).
# CI passes REVISION=<commit SHA>; anything else that could break the JSON is refused.
RUN case "$REVISION" in *[!0-9A-Za-z._-]*|"") echo "invalid REVISION: $REVISION" >&2; exit 1 ;; esac \
 && printf '{"revision":"%s"}\n' "$REVISION" >/usr/share/nginx/html/version.json

# The entrypoint renders templates/nginx/*.template into /tmp/nginx/ at start-up, so /tmp is the only
# writable path (read-only root filesystem friendly). Only CLOUDFORGE_* and the detected
# nameservers are substituted; NGINX's own $variables in the template are left alone.
ENV CLOUDFORGE_BACKEND_URL=http://cloudforge-backend:8080 \
    NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1 \
    NGINX_ENVSUBST_OUTPUT_DIR=/tmp \
    NGINX_ENVSUBST_FILTER="^(CLOUDFORGE_|NGINX_LOCAL_RESOLVERS$)"

USER 101

# On ECS Fargate the /tmp volume (task definition containerPath /tmp) starts empty and root-owned
# 0755, so the nginx user could not write to it. A VOLUME at the same path makes Fargate seed the
# volume from this image directory, owner and mode included (AWS "Fargate bind mounts" docs).
VOLUME ["/tmp"]

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/healthz || exit 1
