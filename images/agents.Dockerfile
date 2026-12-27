# The agents layer (CONTRACT.md), for arm64; amd64 as the base image says. BASE_REF is the base
# image by digest. `prep` is a second context with what prepare.py --layer agents wrote. The
# label com.iraven.aviary.image.agents is given to the build (agents.label).
ARG BASE_REF

FROM ${BASE_REF}
ARG BASE_REF
# oci.invalid/aviary-base is a name no registry can have: only a build context answers it (the build
# hands it the checked layout by digest).
RUN case "$BASE_REF" in oci.invalid/aviary-base|*@sha256:????????????????????????????????????????????????????????????????) ;; \
    *) echo "BASE_REF is not named by digest" >&2; exit 1 ;; esac
ARG IMAGE_ID
RUN --mount=type=bind,from=prep,target=/prep \
    --mount=type=bind,source=images/install-agents.sh,target=/install-agents.sh \
    --mount=type=tmpfs,target=/tmp \
    IMAGE_ID="$IMAGE_ID" bash /install-agents.sh
LABEL com.iraven.aviary.image.kind="agents"
