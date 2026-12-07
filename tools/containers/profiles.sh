#!/bin/sh
# Saves Mochi's container profiles for the system/* images (build them with `flow build containers:images`).
# Run on the machine whose Mochi desktop app pushes settings: it syncs them to the remote machines.
# Paths stay literal (~) so the synced profiles work on macOS and Linux alike.
set -eu
mochi=$(command -v mochi || echo "$HOME/.mochi/bin/mochi")
aws='~/.aws:/home/dev/.aws:ro'
# Bind mounts, because Mochi doesn't take named volumes. build containers:images creates these folders.
cache='~/.cache/mochi-containers'

"$mochi" container set go --image system/go:latest \
    --description "Go toolchain from mise.toml, with mockgen and dlv" \
    --volume "$cache/go-cache":/home/dev/.cache --volume "$cache/go-mod":/home/dev/go/pkg/mod

"$mochi" container set node --image system/node:latest \
    --description "Node from mise.toml; corepack picks pnpm or yarn from packageManager" \
    --volume "$cache/node-cache":/home/dev/.cache

"$mochi" container set terraform --image system/terraform:latest \
    --description "Terraform with read-only AWS credentials and a shared plugin cache" \
    --volume "$cache/terraform-cache":/home/dev/.cache/terraform --volume "$aws"

"$mochi" container set aws --image system/aws:latest \
    --description "AWS CLI v2 with read-only AWS credentials" \
    --volume "$aws"

"$mochi" container set dev --image system/dev:latest \
    --description "Everything across the workspaces: go, node, ruby, terraform, aws, kubectl, helm, yq" \
    --volume "$cache/dev-cache":/home/dev/.cache --volume "$cache/go-mod":/home/dev/go/pkg/mod --volume "$aws"

"$mochi" container list
