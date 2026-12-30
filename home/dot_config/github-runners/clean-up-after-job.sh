#!/usr/bin/env bash
# Leaves no containers behind, and keeps recent images so the next build is faster.
# A failing hook would fail the job, so problems here are ignored.
podman rm --all --force --time 0 --volumes
podman image prune --all --force --filter until=240h
exit 0
