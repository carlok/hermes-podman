# Upgrade and rollback

The image is pinned in two places that must always match:
`compose.yaml` (`image:`) and `deploy/hermes.container` (`Image=`).
`scripts/upgrade.sh` edits both; `scripts/lint.sh` (CI) fails if they differ.

## See what is available

```sh
make upgrade
```

Prints the current pin and the newest release tags on Docker Hub, ordered by
push date (Docker Hub API), hiding `latest`, `stable`, `main`, `rc.*`,
`-desktop` and per-arch tags. Push date, not version sort, because Hermes moved
from date tags (`v2026.9.24`) to semver (`v0.21.6`) and `v2026…` would sort
as "newer". Read the release notes before picking one:
<https://github.com/NousResearch/hermes-agent/releases>.

## Disk space

A new image needs about **twice its unpacked size** free. Rootless Podman cannot
shift UIDs when it mounts an image, so for `keep-id` it writes a second, chowned
copy of every layer when the first container is created. v1.0.7 takes 4.2 GB for
the image and another 4.2 GB for the copy, next to whatever the old version uses.

`make prepare` does both steps while the old version keeps running, and refuses
up front if they will not fit (with a 1 GB margin, `HERMES_SPACE_MARGIN_MB`).
`make upgrade` and `make up` run it too. Without it, `make down && make up` on a
nearly full disk removes the working container and then cannot create the new one
(seen on 2026-12-18, v0.22.5 → v1.0.7).

To free space, list the local Hermes images and remove the ones you no longer run:

```sh
podman images --digests docker.io/nousresearch/hermes-agent
podman rmi <image id>     # without -f, Podman refuses an image that is in use
```

This also deletes the shifted copy. `podman image prune` does **not** help: images
pinned by digest show `<none>` as their tag but do not count as dangling.
Removing the previous image costs you only the download if you roll back.

## Upgrade

```sh
make upgrade VERSION=v0.21.7     # example tag; use one that make upgrade listed
make verify
git commit -am "Upgrade Hermes to v0.21.7"
```

What `scripts/upgrade.sh` does, in order:

1. Refuses moving or non-release tags (`latest`, `stable`, `main`, `rc.*`, `*desktop*`).
2. Looks up the digest: `skopeo inspect --format '{{.Digest}}' docker://docker.io/nousresearch/hermes-agent:<tag>`.
   Nothing is typed by hand.
3. If the pin is unchanged, stops ("Already pinned").
4. Checks free space, pulls `<tag>@<digest>` and creates its shifted copy. The old
   version is still running; if this fails, nothing has been stopped or re-pinned.
5. `scripts/backup.sh` (stops the container, tars data/, restarts it).
6. Rewrites `image:` in compose.yaml and `Image=` in deploy/hermes.container.
7. `podman-compose down && podman-compose up -d`, prints the new `hermes --version`.

On first start the new version migrates `config.yaml` if its schema changed
and writes a timestamped backup of the old config first (Hermes docs). Set
`HERMES_SKIP_CONFIG_MIGRATION=1` in `.env` to prevent that.

If you run the **Quadlet** unit instead of compose, do the steps by hand:
`./scripts/upgrade.sh` would start a compose container. Run
`./scripts/backup.sh`, edit both pins with the skopeo digest, then
`cp deploy/hermes.container ~/.config/containers/systemd/ && systemctl --user daemon-reload && systemctl --user restart hermes.service`.

Unverified: CI only runs the "same version" path of upgrade.sh. An upgrade to
a different version has not been run end to end.

## Roll back

The previous pin is in git history and the pre-upgrade backup is in `backups/`
(its file name ends in the old tag).

```sh
make down
git log --oneline -- compose.yaml                 # find the commit before the upgrade
git checkout <commit> -- compose.yaml deploy/hermes.container
make restore ARCHIVE=backups/hermes-data-<time>-v0.21.6.tar.gz   # only if the new version changed data
make up
make verify
git commit -am "Roll back Hermes to v0.21.6"
```

Restoring data is needed when the newer version migrated `config.yaml` or
databases in a way the old one cannot read. The old image is still in local
storage until you remove it, so no download is needed; otherwise Podman pulls
it again by digest. Remove old images when you are happy (see "Disk space").

## Slim backups

`make backup` archives all of `data/`. `make backup SLIM=1` skips what can be
downloaded again: `installs/` (Hermes dependency environments), `cache/uv/`,
`home/.npm/_cacache/`, `.rustup/` and `.cargo/registry/`. On one host these were
most of a 1.4 GB archive. The file name ends in `-slim.tar.gz`.

CI checks that a fresh deployment boots from a slim restore. It does not cover
plugins you added or toolchains the agent installed: after restoring one, check
`hermes plugins list` and `hermes memory status`, and reinstall Rust if you use it.
Take a full backup before an upgrade if you have the space.

## Repo-first pin bumps

`make upgrade VERSION=<tag>` edits `compose.yaml` and `deploy/hermes.container` in place
and then asks you to commit the change. If you would rather keep the checkout clean, make
the bump the commit instead:

1. Resolve the digest — never type it by hand:

   ```sh
   curl -fsS https://hub.docker.com/v2/repositories/nousresearch/hermes-agent/tags/vX.Y.Z \
     | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["name"], d["digest"], d["last_updated"][:19])'
   # or: skopeo inspect --format '{{.Digest}}' docker://docker.io/nousresearch/hermes-agent:vX.Y.Z
   ```

2. Commit **both** files to `main` in one commit, with the tag, the digest and the
   publish date in the message.
3. On the host:

   ```sh
   git pull --ff-only && make prepare && make backup && make down && make up && make verify
   ```

Rollback then becomes `git revert --no-edit HEAD && make down && make up && make verify`,
with the same data-restore caveat as above.

## Verifying an upgrade (do not gate on log greps)

A connect line is not proof, and its absence is not a failure: from v0.22 the messaging
connect is logged through the logger into `data/logs/`, not to container stdout, so a
check that greps `podman logs` can declare failure seconds after a healthy connect.
Gate on these instead:

```sh
hermes --version                      # exact target tag
grep '^_config_version' data/config.yaml
hermes gateway status
hermes cron list                      # same ids, schedules and enabled flags
hermes memory status                  # provider still installed and active
make verify
```

A `gateway.exit_nonzero` line in `data/logs/gateway-exit-diag.log` is usually the teardown
of a rollback rather than a crash — compare against `data/logs/container-boot.log` first.

## Upgrading across v0.21 → v0.22

- Config migrates on first start (`_config_version` 50 → 51) and the runtime moves from
  Python 3.14.7 to 3.14.9. Allow ~20 s before the gateway reaches the platform.
- `session_reset` idle/daily modes are retired: `session_reset: {mode: none}` only warns;
  clear it with `hermes config unset session_reset`.
- Memory providers left core (holographic, retaindb, honcho, mem0, hindsight, supermemory,
  openviking). A profile that still names one boots with "could not be installed
  automatically"; install it explicitly:

  ```sh
  hermes plugins install holographic --yes-deps --enable
  ```

  Without `--yes-deps` a non-interactive install refuses and installs nothing. The plugin
  lands in the profile's `plugins/` directory, which lives on the data volume.
- Inside an s6 container, `gateway.host_rendezvous: ignoring host record … owned by uid
  10000 (expected 0)` repeats every ~5 s: the unprivileged gateway writes the record while
  the root supervisor expects a root-owned one. It does not block the platform connect.

## Upgrading across v0.22 → v1.0

- The first boot migrates the config (`_config_version` 51 → 59) and installs default
  plugins before the gateway starts. It took about 2m20s; `make verify` waits up to
  5 minutes. Do not restart the container meanwhile.
- The gateway's s6 slot is now `profile-gateways` (was `gateway-default`).
- v1.0.0 removed `hermes_state_wal`, which the holographic memory plugin 0.22.0
  imports. Update it after the upgrade, inside `make shell`:

  ```sh
  hermes plugins update holographic     # 0.30.0 or newer
  hermes plugins list
  ```

- Hermes may restart its gateway by itself after a plugin install or update, to switch
  to the new dependency environment. Telegram drops for under a minute.
