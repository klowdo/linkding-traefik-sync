FROM alpine:3.19

RUN apk add --no-cache \
    bash \
    curl \
    jq

COPY sync.sh /usr/local/bin/sync.sh
RUN chmod +x /usr/local/bin/sync.sh

HEALTHCHECK --interval=60s --timeout=10s --start-period=30s --retries=3 \
    CMD test -f /tmp/healthy

USER nobody

ENTRYPOINT ["/usr/local/bin/sync.sh"]
