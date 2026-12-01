# The VPN watcher. Alpine brings the shell, awk and getent; curl is the only addition.
FROM alpine:3.24
RUN apk add --no-cache curl
COPY watch.sh /usr/local/bin/watch.sh
ENTRYPOINT ["/usr/local/bin/watch.sh"]
