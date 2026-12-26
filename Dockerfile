# The benchmark environment: every tool pinned by image digest or checksum. x86-64 only.
FROM otel/opentelemetry-collector:0.167.0@sha256:5aa3a4501ec3748a48ec7bc1558ce8803d8250f3f859cd8fbc789f3f771dac83 AS collector

FROM node:26.15.1-trixie-slim@sha256:a74d637856659a6f5bb7e8e815a0c9c0be1901711ae0d0279c1e8a53e8d0c27e
COPY --from=collector /otelcol /usr/local/bin/otelcol
ADD --chmod=755 --checksum=sha256:85c6eb98066b8c8bd513b2dd96fafd8f9863249ea653606bae1ca2e3a75c43d2 \
  https://github.com/hatoo/oha/releases/download/v1.17.0/oha-linux-amd64 /usr/local/bin/oha
ADD --chmod=755 --checksum=sha256:b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f \
  https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-linux-amd64 /usr/local/bin/jq

WORKDIR /bench
COPY benchmarks/http/node/package.json benchmarks/http/node/package-lock.json benchmarks/http/node/
RUN npm ci --prefix benchmarks/http/node
COPY bench ./
COPY benchmarks benchmarks
ENTRYPOINT ["./bench"]
CMD ["http", "node"]
