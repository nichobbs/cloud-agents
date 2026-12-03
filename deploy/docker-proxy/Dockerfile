# The mediating Docker proxy (docs/runner-isolation.md): standard library only, no
# third-party packages. The base tag is pinned; override the whole reference (a digest,
# a mirror) with --build-arg PYTHON_IMAGE=... when you want it pinned by digest.
ARG PYTHON_IMAGE=python:3.12.8-slim-bookworm
FROM ${PYTHON_IMAGE}

# A fixed non-root uid. It reaches the daemon socket through the socket's own group
# (compose `group_add`), never by being root.
RUN useradd --system --uid 10002 --no-create-home --shell /usr/sbin/nologin dockerproxy

WORKDIR /app
COPY policy.py proxy.py /app/
COPY policy.json /etc/docker-proxy/policy.json
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1

USER 10002:10002
EXPOSE 2375
HEALTHCHECK --interval=15s --timeout=5s --retries=3 CMD ["python3", "-c", "import http.client,sys; c=http.client.HTTPConnection('127.0.0.1', 2375, timeout=3); c.request('GET', '/_ping'); sys.exit(0 if c.getresponse().status == 200 else 1)"]
ENTRYPOINT ["python3", "/app/proxy.py"]
