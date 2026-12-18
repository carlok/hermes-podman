#!/usr/bin/env bash
# Get the pinned image ready to start, without touching the running container:
# check free space, pull, and create the UID-shifted copy that keep-id needs.
# Run it before `make down`, so a full disk or a failed pull costs no downtime.
# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

prepare_image "$(image_ref)"
