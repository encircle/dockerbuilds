FROM alpine:3.21

COPY entrypoint.sh /usr/local/bin
RUN apk --no-cache add memcached && chown memcached:memcached /usr/local/bin/entrypoint.sh && chmod +x /usr/local/bin/entrypoint.sh

# Upgrade packages
RUN apk update \
 && apk upgrade

USER memcached
EXPOSE 11211

# 127.0.0.1, not localhost: memcached listens on IPv4 only and nc tries ::1 first
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
    CMD echo stats | nc -w 2 127.0.0.1 11211 | grep -q pid || exit 1

CMD ["/usr/local/bin/entrypoint.sh"]
