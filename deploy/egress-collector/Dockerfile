ARG PYTHON_IMAGE=python:3.12.8-slim-bookworm
FROM ${PYTHON_IMAGE}
RUN useradd --system --uid 10001 collector \
    && mkdir -p /var/lib/egress-collector && chown collector /var/lib/egress-collector
COPY collector.py /app/collector.py
USER collector
ENTRYPOINT ["python3", "/app/collector.py"]
