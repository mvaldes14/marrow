FROM ubuntu:24.04 AS build

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates clang curl git libssl-dev pkg-config python3 \
    && rm -rf /var/lib/apt/lists/*
ENV PATH="/root/.blood/bin:${PATH}"
RUN curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version 0.0.28 \
    && blood toolchain install 0.0.27
WORKDIR /src
COPY . .
RUN blood toolchain use 0.0.27 \
    && blood pkg lock \
    && blood test \
    && blood lint \
    && blood build marrow.main -o /out/marrow

FROM ubuntu:24.04 AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl python3 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /out/marrow /usr/local/bin/marrow
COPY scripts/ /opt/marrow/scripts/
COPY tests/ /opt/marrow/tests/
WORKDIR /opt/marrow
ENTRYPOINT ["marrow"]
