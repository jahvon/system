# Images for Mochi's container profiles. Build them all with `flow build containers:images`.
# Tool versions come from mise: the global dotfiles mise.toml plus ./mise.toml.

FROM debian:trixie-slim AS base
RUN apt-get update \
    && apt-get install -y --no-install-recommends bash ca-certificates curl git gnupg jq libatomic1 make openssh-client unzip xz-utils \
    && rm -rf /var/lib/apt/lists/*
ENV MISE_DATA_DIR=/opt/mise \
    MISE_CONFIG_DIR=/etc/mise \
    MISE_CACHE_DIR=/tmp/mise-cache \
    MISE_YES=1
RUN curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh
COPY --from=dotfiles mise.toml /etc/mise/config.toml
COPY mise.toml /etc/mise/conf.d/images.toml
COPY install-tools.sh /usr/local/bin/install-tools
# Profiles run as the host user on Linux, so home and caches must be writable by any uid.
ENV HOME=/home/dev \
    XDG_CACHE_HOME=/home/dev/.cache \
    GOPATH=/home/dev/go \
    GOFLAGS=-buildvcs=false \
    COREPACK_HOME=/home/dev/.cache/corepack \
    COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    npm_config_cache=/home/dev/.cache/npm \
    TF_PLUGIN_CACHE_DIR=/home/dev/.cache/terraform
RUN mkdir -p /home/dev/.cache/terraform /home/dev/go/pkg/mod /home/dev/.aws \
    && chmod -R 1777 /home/dev
WORKDIR /workspace

FROM base AS go
RUN install-tools go \
    && GOBIN=/usr/local/bin go install go.uber.org/mock/mockgen@latest \
    && GOBIN=/usr/local/bin go install github.com/go-delve/delve/cmd/dlv@latest \
    && go clean -cache -modcache && chmod -R 1777 /home/dev

FROM base AS node
RUN install-tools node && corepack enable --install-directory /usr/local/bin && chmod -R 1777 /home/dev

FROM base AS terraform
RUN install-tools terraform

FROM base AS aws
RUN install-tools aws-cli

FROM base AS dev
RUN install-tools go node ruby terraform aws-cli kubectl helm yq \
    && corepack enable --install-directory /usr/local/bin \
    && GOBIN=/usr/local/bin go install go.uber.org/mock/mockgen@latest \
    && GOBIN=/usr/local/bin go install github.com/go-delve/delve/cmd/dlv@latest \
    && go clean -cache -modcache && chmod -R 1777 /home/dev
