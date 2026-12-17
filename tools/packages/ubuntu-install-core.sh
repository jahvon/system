#!/bin/bash

# f:verb=install f:name=ubuntu
# f:desc=Install core packages on Ubuntu systems (equivalent to core Brewfile packages)

set -e

echo "Updating package lists..."
sudo apt-get update

echo "Installing core Ubuntu packages..."

# Core utilities (equivalent to macOS Homebrew core)
sudo apt-get install -y \
  curl \
  wget \
  telnet \
  openssl \
  jq \
  gawk \
  tmux \
  zsh \
  git \
  openssh-client \
  ca-certificates \
  build-essential

# Shell tools (node, go, and ruby come from mise, not apt)
sudo apt-get install -y \
  python3 \
  unzip \
  fzf \
  ripgrep \
  fd-find \
  neovim

# gh from GitHub's own apt repo: Ubuntu's package lags years behind, and its `gh pr edit` fails
# against GitHub's API
echo "Installing gh..."
sudo mkdir -p -m 755 /etc/apt/keyrings /etc/apt/sources.list.d
out=$(mktemp)
wget -nv -O "$out" https://cli.github.com/packages/githubcli-archive-keyring.gpg
sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg < "$out" > /dev/null
rm -f "$out"
sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" |
  sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
sudo apt-get update
sudo apt-get install -y gh

# Native libraries node-gyp packages build against (node-canvas needs cairo, pango and the image codecs)
sudo apt-get install -y \
  pkg-config \
  libcairo2-dev \
  libpango1.0-dev \
  libjpeg-dev \
  libgif-dev \
  librsvg2-dev

# Install yq (not available in standard apt repos)
echo "Installing yq..."
YQ_VERSION="v4.40.5"
sudo wget -qO /usr/local/bin/yq "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_$(dpkg --print-architecture)"
sudo chmod +x /usr/local/bin/yq

echo "Cleaning up..."
sudo apt-get autoremove -y
sudo apt-get clean

echo "[DONE] Core packages installed successfully"
