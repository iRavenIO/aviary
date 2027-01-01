# The base image (CONTRACT.md). It is built for arm64; `--platform linux/amd64` builds amd64 once
# prepare.py has its pins. The build context is the repository root; `prep` is a second context
# with what prepare.py wrote.
#
# BASE_IMAGE and GO_IMAGE are pinned by digest; another one is given as name@sha256:...
# Target `system` is the base without the guest program, for a try that adds it with crane.
# ubuntu:24.04, the release of the VM images, the digest of its index.
ARG BASE_IMAGE=docker.io/library/ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09
# golang:1.27.5-bookworm, the digest of its index.
ARG GO_IMAGE=docker.io/library/golang:1.27.5-bookworm@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e

FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS guest
ARG TARGETARCH
ARG VERSION
# A name without a digest stops the build.
ARG BASE_IMAGE
ARG GO_IMAGE
RUN for i in "$BASE_IMAGE" "$GO_IMAGE"; do \
      echo "$i" | grep -Eqx '[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}' || { echo "not named by digest: $i" >&2; exit 1; }; \
    done
# The module and each module that its go.mod replaces, at their places in the repository.
COPY guest/linux /src/guest/linux
COPY go/files /src/go/files
COPY go/link /src/go/link
WORKDIR /src/guest/linux
RUN CGO_ENABLED=0 GOOS=linux GOARCH="$TARGETARCH" GOWORK=off GOFLAGS=-mod=readonly \
    go build -trimpath -ldflags "-s -w -buildid= -X main.version=$VERSION" -o /out/aviary-guest ./cmd/aviary-guest

FROM ${BASE_IMAGE} AS system
ARG VERSION
ARG IMAGE_ID
RUN --mount=type=bind,from=prep,target=/prep \
    --mount=type=bind,source=images/install-base.sh,target=/install-base.sh \
    --mount=type=tmpfs,target=/tmp \
    IMAGE_ID="$IMAGE_ID" bash /install-base.sh
LABEL com.iraven.aviary.image.contract="1" \
      com.iraven.aviary.image.kind="base" \
      org.opencontainers.image.version="$VERSION" \
      org.opencontainers.image.licenses="Apache-2.0"
USER 0

FROM system AS base
COPY --from=guest --chown=0:0 --chmod=0755 /out/aviary-guest /usr/local/libexec/aviary-guest
ENTRYPOINT ["/usr/local/libexec/aviary-guest"]
