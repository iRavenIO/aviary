# The images of the chart, from one source. The build context is the repository root.
#
#   target system: aviary-operator, aviary-relay, aviary-core, aviary-netcheck (value `image`)
#   target keeper: aviary-keeper, av-netstack, av-proxy, av-injector (value `keeperImage`)
#
# GO_IMAGE is a Go 1.27 image by digest; another one is given as name@sha256:...
# VERSION is the tag without its "v". The end images start from nothing: no shell, no package
# manager. They run as a number that is not root, with a read-only root file system. The pods
# give each container its own number (chart, go/operator/runs/pods.go). No program has a
# setuid bit or a file capability: the keeper pod drops all capabilities.
# golang:1.27.5-bookworm, the digest of its index.
ARG GO_IMAGE=docker.io/library/golang:1.27.5-bookworm@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e

FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS modules
ARG GO_IMAGE
RUN echo "$GO_IMAGE" | grep -Eqx '[a-z0-9][a-z0-9._:/-]*@sha256:[0-9a-f]{64}' || { echo "GO_IMAGE is not named by digest" >&2; exit 1; }
ENV CGO_ENABLED=0 GOWORK=off GOTOOLCHAIN=local
WORKDIR /src
COPY go ./go
COPY gateway ./gateway
# The only step of the build that reaches the network. go.sum holds what each module must be.
RUN for m in go/operator go/core go/keeper gateway; do (cd "$m" && go mod download) || exit 1; done

FROM modules AS build
ARG TARGETARCH
ARG VERSION
ENV GOFLAGS=-mod=readonly GOPROXY=off GOOS=linux
RUN --network=none test -n "$VERSION"
RUN --network=none mkdir -p /out/system /out/keeper
# The folders of the end images. A COPY with --chmod gives a folder it has to make the mode of the file, and nobody could enter it.
RUN --network=none mkdir -p /tree/usr/local/bin /tree/usr/local/share/aviary/rules /tree/usr/local/share/aviary/agents /tree/usr/local/share/aviary/built-in-rules /tree/usr/share/licenses/aviary && chmod -R 0755 /tree
# The hook sets, a folder for each agent that has some.
COPY apps/Aviary/Resources/hook-sets/ /hook-sets/
RUN --network=none find /hook-sets -name README.md -delete && chmod -R u=rwX,go=rX /hook-sets
RUN --network=none cd go/operator && GOARCH="$TARGETARCH" go build -trimpath -ldflags "-s -w -buildid= -X main.version=$VERSION" \
    -o /out/system/ ./cmd/aviary-operator ./cmd/aviary-relay ./cmd/aviary-netcheck
RUN --network=none cd go/core && GOARCH="$TARGETARCH" go build -trimpath -ldflags "-s -w -buildid= -X main.version=$VERSION" \
    -o /out/system/ ./cmd/aviary-core
RUN --network=none cd go/keeper && GOARCH="$TARGETARCH" go build -trimpath -ldflags "-s -w -buildid= -X main.version=$VERSION" \
    -o /out/keeper/ ./cmd/aviary-keeper
RUN --network=none cd gateway && GOARCH="$TARGETARCH" go build -trimpath -ldflags "-s -w -buildid= -X main.version=$VERSION" \
    -o /out/keeper/ ./cmd/av-netstack ./cmd/av-proxy ./cmd/av-injector ./cmd/av-line

FROM scratch AS system
ARG VERSION
COPY --from=build --chown=0:0 /tree/ /
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --chmod=0444 LICENSE NOTICE /usr/share/licenses/aviary/
# The operator reads which folders of root the agent of a run needs.
COPY --chmod=0444 apps/Aviary/Resources/agents/*.json /usr/local/share/aviary/agents/
COPY --from=build --chown=0:0 --chmod=0755 /out/system/ /usr/local/bin/
LABEL org.opencontainers.image.version="$VERSION" \
      org.opencontainers.image.licenses="Apache-2.0"
USER 10010:10010

FROM scratch AS keeper
ARG VERSION
COPY --from=build --chown=0:0 /tree/ /
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --chmod=0444 LICENSE NOTICE /usr/share/licenses/aviary/
# The request schemas av-proxy reads (--rules).
COPY --chmod=0444 apps/Aviary/Resources/rules/*.json /usr/local/share/aviary/rules/
# The definitions of the agents, which say how each one starts.
COPY --chmod=0444 apps/Aviary/Resources/agents/*.json /usr/local/share/aviary/agents/
# The rules of the network that an agent gets with its sign-in.
COPY --chmod=0444 apps/Aviary/Resources/built-in-rules/rules.json /usr/local/share/aviary/built-in-rules/
COPY --from=build --chown=0:0 /hook-sets/ /usr/local/share/aviary/hook-sets/
# The country table (NOTICE names its source and licence), for run.network.blockCountries.
COPY --chmod=0444 apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin /usr/local/share/aviary/geoip.bin
COPY --from=build --chown=0:0 --chmod=0755 /out/keeper/ /usr/local/bin/
LABEL org.opencontainers.image.version="$VERSION" \
      org.opencontainers.image.licenses="Apache-2.0"
USER 10000:10000
