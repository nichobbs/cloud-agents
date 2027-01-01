# The egress proxy with its config baked in (see caddy.Dockerfile for why). The base image is
# chosen in docker-compose.coolify.yml (CLOUD_AGENTS_EGRESS_PROXY_IMAGE, pinned by digest).
ARG EGRESS_PROXY_IMAGE
FROM ${EGRESS_PROXY_IMAGE}
COPY egress/squid.conf egress/allowed-domains.txt egress/start.sh egress/run-auth.pl /etc/squid/
