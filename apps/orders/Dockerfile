# Multi-stage build: the Go toolchain stays in the builder, the final image only holds
# a static binary on distroless (no shell, no package manager, non-root user).
FROM golang:1.27.5-alpine@sha256:373193bcdbf03ded14f4fce730caddd5fd877bebf719d7829c50a75589e45c8d AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /orders .

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /orders /orders
# Numeric UID of the distroless "nonroot" user: runAsNonRoot can only verify numeric users.
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/orders"]
