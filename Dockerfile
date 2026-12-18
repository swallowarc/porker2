# ===== Flutter Dependencies Stage =====
# Cache Flutter dependencies separately to avoid re-downloading on code changes
# Web assets are architecture-independent: build once on the native build
# platform instead of once per target platform under QEMU
# Image is built by https://github.com/swallowarc/flutter-builder and tagged with
# the Flutter version it contains. Renovate (dockerfile manager) proposes bumps
# as new versions are published to ghcr.io
FROM --platform=$BUILDPLATFORM ghcr.io/swallowarc/flutter-builder:3.47.8 AS flutter_deps

WORKDIR /app

# Copy only dependency files first for better caching
COPY frontend/pubspec.yaml frontend/pubspec.lock ./
RUN flutter pub get

# ===== Flutter Build Stage =====
FROM flutter_deps AS build_frontend

WORKDIR /app

# Copy the rest of frontend code
COPY frontend/ ./

# Build without re-fetching dependencies (--no-pub flag)
RUN flutter build web --release --no-pub

# ===== Go Dependencies Stage =====
# Cache Go modules separately
# Runs on the native build platform; the target binary is cross-compiled
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS go_deps

WORKDIR /app

# Install git for fetching dependencies
RUN apk add --no-cache git

# Copy only go.mod and go.sum for dependency caching
COPY backend/go.mod backend/go.sum ./
RUN go mod download && go mod verify

# ===== Go Build Stage =====
FROM go_deps AS build_backend

WORKDIR /app

# Copy the backend source code
COPY backend/ ./

# Build with optimizations
# - CGO_ENABLED=0 for static binary (also what makes cross-compilation safe)
# - GOOS/GOARCH from BuildKit so each target platform gets a native binary
# - ldflags -s -w to strip debug info and reduce binary size
# - trimpath to remove file system paths from binary
ARG TARGETOS TARGETARCH
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -ldflags="-s -w" -trimpath -o server cmd/porker2/main.go

# ===== Final Stage =====
FROM nginx:1.31.11-alpine AS final

WORKDIR /app

# Upgrade installed packages first so Alpine security fixes that the nginx base image
# has not picked up yet (e.g. busybox) are applied, then install ca-certificates for HTTPS connections
RUN apk upgrade --no-cache && \
    apk add --no-cache ca-certificates tzdata

# Copy built artifacts from previous stages
COPY --from=build_frontend /app/build/web /usr/share/nginx/html
COPY --from=build_backend /app/server .
COPY nginx.conf /etc/nginx/nginx.conf

# Create a non-root user for better security
RUN adduser -D -u 1001 appuser && \
    chown -R appuser:appuser /app && \
    chown -R appuser:appuser /usr/share/nginx/html && \
    chown -R appuser:appuser /var/cache/nginx && \
    chown -R appuser:appuser /var/log/nginx && \
    mkdir -p /tmp && \
    chown -R appuser:appuser /tmp

# Health check
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget --no-verbose --tries=1 --spider http://localhost:8081/health || exit 1

# Expose ports
# - 8081: HTTP/1.1 (health check, static assets, fallback)
# - 8082: h2c (Envoy Gateway → nginx → grpc_pass → Connect server)
# - 8080: Connect/gRPC backend (h2c, internal)
EXPOSE 8081 8082 8080

# Switch to non-root user
USER appuser

# Start both services
CMD ["sh", "-c", "./server & nginx -g 'daemon off;'"]