# The keeper image of this commit with the injector that answers as a model itself (gateway/internal/standin). For the pod tests
# alone: no release builds it, and nothing pushes it. `injector` is a context with that one program.
FROM oci.invalid/aviary-keeper
COPY --from=injector --chown=0:0 --chmod=0755 av-injector /usr/local/bin/av-injector
