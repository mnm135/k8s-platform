# Multi-stage build: the Go toolchain stays in the builder, the final image only holds
# a static binary on distroless (no shell, no package manager, non-root user).
# The builder runs on the build machine's platform and cross-compiles for the target, so a
# multi-arch image (amd64 for CI, arm64 for EKS and for kind on Apple Silicon) needs no emulation.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
ARG TARGETOS TARGETARCH
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /orders .

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /orders /orders
# Numeric UID of the distroless "nonroot" user: runAsNonRoot can only verify numeric users.
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/orders"]
