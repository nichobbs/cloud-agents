# The callback-only gateway with its Caddyfile baked in (see caddy.Dockerfile for why).
FROM caddy:2
COPY egress/callback-gateway.Caddyfile /etc/caddy/Caddyfile
