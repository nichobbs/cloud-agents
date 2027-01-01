# The model proxy's front with its Caddyfile baked in (see caddy.Dockerfile for why).
FROM caddy:2
COPY model-proxy/Caddyfile /etc/caddy/Caddyfile
