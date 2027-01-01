# Coolify variant of the public caddy: the Caddyfile is baked in, not bind-mounted.
# Coolify never puts the repository's files at a bind mount's host path (it makes empty
# directories there), so docker-compose.coolify.yml takes all its config through build contexts.
FROM caddy:2
COPY Caddyfile.coolify /etc/caddy/Caddyfile
