#!/usr/bin/env bash
# Starts one runner inside its container.
podman system service --time=0 "$DOCKER_HOST" &
exec /home/runner/run.sh
