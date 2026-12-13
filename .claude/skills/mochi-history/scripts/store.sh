#!/bin/sh
# Run the store tool from source; Go caches the build after the first run.
cd "$(dirname "$0")/store" && exec go run . "$@"
