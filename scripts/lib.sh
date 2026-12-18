# shellcheck shell=bash disable=SC2034  # variables are used by the scripts that source this file
# Shared helpers. Sourced by the other scripts; not executable on its own.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_DIR="$REPO_DIR/data"
BACKUP_DIR="$REPO_DIR/backups"
CONTAINER=hermes
COMPOSE="${COMPOSE:-podman-compose}"
# Must match compose.yaml (userns_mode / user).
USERNS="keep-id:uid=10000,gid=10000"

# The pinned image reference, read from compose.yaml so there is one source.
image_ref() {
    sed -n 's/^[[:space:]]*image:[[:space:]]*//p' "$REPO_DIR/compose.yaml" | sed -n 1p
}

# Version tag part of the image reference (e.g. v0.21.6).
image_tag() {
    local ref; ref="$(image_ref)"; ref="${ref%@*}"; echo "${ref##*:}"
}

is_running() {
    [ "$(podman inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" = "true" ]
}

compose() {
    # compose.yaml is the portable definition; a machine-local compose.override.yaml
    # (gitignored, absent in CI) is merged on top when it exists.
    local files=(-f compose.yaml)
    [ -f "$REPO_DIR/compose.override.yaml" ] && files+=(-f compose.override.yaml)
    (cd "$REPO_DIR" && "$COMPOSE" "${files[@]}" "$@")
}

ensure_env_file() {
    if [ ! -f "$REPO_DIR/.env" ]; then
        cp "$REPO_DIR/.env.example" "$REPO_DIR/.env"
        chmod 600 "$REPO_DIR/.env"
        echo "Created .env from .env.example"
    fi
}

ensure_data_dir() {
    mkdir -p "$DATA_DIR"
    chmod 700 "$DATA_DIR"
}

# One-off container with the same image, mapping and mount as the service.
# Usage: run_oneoff [podman run options...] -- [hermes args...]
run_oneoff() {
    local opts=()
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do opts+=("$1"); shift; done
    [ "${1:-}" = "--" ] && shift
    podman run --rm "${opts[@]}" \
        --userns "$USERNS" --user 0:0 \
        --env-file "$REPO_DIR/.env" \
        -v "$DATA_DIR:/opt/data" \
        "$(image_ref)" "$@"
}

# True when the Quadlet unit (deploy/hermes.container) manages the container.
quadlet_active() {
    systemctl --user is-active --quiet hermes.service 2>/dev/null
}

# Stop/start the container through whoever owns it: systemd for Quadlet
# (its container is --rm and Restart=always would fight `podman stop`),
# podman otherwise.
stop_hermes() {
    if quadlet_active; then systemctl --user stop hermes.service
    else podman_stop; fi
}

# `podman stop` that tolerates a failed network cleanup once the container is
# really stopped. Podman 5 on Ubuntu 26.04 (rootless, pasta) can exit 125 with
# "rootless netns: kill network process: permission denied" after a clean stop.
podman_stop() {
    if ! podman stop -t 30 "$CONTAINER" >/dev/null; then
        is_running && return 1
        echo "note: container stopped; ignoring podman's network cleanup error" >&2
    fi
}
start_hermes() {
    if [ "${1:-}" = quadlet ]; then systemctl --user start hermes.service
    else podman start "$CONTAINER" >/dev/null; fi
}

# `podman-compose down`, tolerating the same network cleanup error: succeed
# once the container is gone.
compose_down() {
    compose down && return 0
    podman rm -f "$CONTAINER" >/dev/null 2>&1 || true
    if podman container exists "$CONTAINER"; then return 1; fi
}

# --- Image preparation ------------------------------------------------------
# Rootless overlay cannot shift UIDs at mount time, so for keep-id Podman
# writes a second, chowned copy of the whole image when the first container is
# created from it. A new image therefore needs about twice its unpacked size.

# yes / no / unknown: does local image $1 already have its UID-shifted copy?
image_has_shifted_copy() {
    local id root
    id="$(podman image inspect --format '{{.Id}}' "$1")"
    root="$(podman info --format '{{.Store.GraphRoot}}')"
    python3 - "$root/overlay-images/images.json" "$id" <<'PY' 2>/dev/null || echo unknown
import json, sys
images = json.load(open(sys.argv[1]))
image = next(i for i in images if i["id"] == sys.argv[2])
print("yes" if image.get("mapped-layers") else "no")
PY
}

# Megabytes that starting image $1 will still write to container storage.
image_space_needed_mb() {
    local size compressed
    if podman image exists "$1"; then
        # "unknown" must not block a start that may need no space at all.
        [ "$(image_has_shifted_copy "$1")" = no ] || { echo 0; return; }
        size="$(podman image inspect --format '{{.Size}}' "$1")"
        echo $((size / 1048576))
    else
        # The registry only knows the compressed size. Hermes unpacks to about
        # 2.9x that (v1.0.7: 1446 MB -> 4225 MB); count 3x, for two copies.
        # skopeo rejects references with both a tag and a digest.
        compressed="$(skopeo inspect "docker://${1%%:*}@${1##*@}" \
            | python3 -c 'import json, sys; print(sum(l["Size"] for l in json.load(sys.stdin)["LayersData"]))')" \
            || { echo "Cannot read the size of $1 from the registry." >&2; return 1; }
        echo $((compressed * 3 * 2 / 1048576))
    fi
}

# Fail, before anything is stopped, if image $1 will not fit.
require_image_space() {
    local need free root margin="${HERMES_SPACE_MARGIN_MB:-1024}"
    need="$(image_space_needed_mb "$1")" || return 1
    [ "$need" -gt 0 ] || return 0
    root="$(podman info --format '{{.Store.GraphRoot}}')"
    free="$(df -Pm "$root" | awk 'NR==2 {print $4}')"
    echo "Disk: image needs about $need MB plus $margin MB margin; $free MB free in $root"
    if [ "$free" -lt $((need + margin)) ]; then
        echo "Not enough free space for $1. Nothing was stopped or changed." >&2
        echo "See 'Disk space' in docs/UPGRADE.md for what to remove." >&2
        return 1
    fi
}

# Pull image $1 and create its shifted copy. Safe while Hermes is running.
prepare_image() {
    local tmp="hermes-prepare-$$"
    require_image_space "$1" || return 1
    if ! podman image exists "$1"; then
        echo "Pulling $1 ..."
        podman pull "$1" >/dev/null || return 1
    fi
    if [ "$(image_has_shifted_copy "$1")" != yes ]; then
        echo "Creating the UID-shifted copy (can take a minute) ..."
        # Created, never started. The copy belongs to the image and outlives it.
        podman create --name "$tmp" --userns "$USERNS" --user 0:0 "$1" >/dev/null || return 1
        podman rm "$tmp" >/dev/null || return 1
    fi
    echo "Image ready: $1"
}
