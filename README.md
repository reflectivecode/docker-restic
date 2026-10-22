# docker-restic

A small Docker image that automatically **restores** and **backs up** one or more directories using [restic](https://restic.net/) with an S3-compatible bucket (AWS S3, Backblaze B2, MinIO, Wasabi, Cloudflare R2, and others).

## Purpose

The image is meant to run alongside other containers whose data lives in volumes or bind mounts. Point it at those directories and it will:

- **Restore on first run.** If a directory has never been managed by this container and the remote repository already has snapshots, the directory is wiped and the latest snapshot is restored and verified. A fresh host (or a rebuilt server) gets its data back without any manual steps.
- **Back up on every run.** Each directory is backed up to its own restic repository. The repository is created automatically if it does not exist yet.
- **Apply retention.** Old snapshots are forgotten and the repository is pruned according to a time-based retention policy.
- **Report health.** A Docker `HEALTHCHECK` and an optional push URL (for example [Uptime Kuma](https://github.com/louislam/uptime-kuma) or [Healthchecks.io](https://healthchecks.io/)) show whether the most recent backups succeeded.

## Images

Images are built for `linux/amd64` and `linux/arm64` and published on every push to `master`:

- Docker Hub: `reflectivecode/docker-restic`
- GitHub Container Registry: `ghcr.io/reflectivecode/docker-restic`

## Usage

### Directory layout

The container treats **every subdirectory of its working directory** as a separate backup target. Mount each directory you want backed up as a subdirectory of a common parent (such as `/data`), and set the container's working directory to that parent.

The default working directory is `/data`. To use a different parent, set `working_dir:` in Compose or `-w` with `docker run`.

The subdirectory name is used in environment variable names, so it may only contain letters, digits, and underscores (for example `app_db`, not `app-db`).

### Docker Compose example

```yaml
services:
  restic:
    image: reflectivecode/docker-restic
    restart: unless-stopped
    environment:
      AWS_ACCESS_KEY_ID: your-access-key
      AWS_SECRET_ACCESS_KEY: your-secret-key
      INTERVAL: 3600 # back up every hour
      PUSH_URL: https://uptime.example.com/api/push/abc123?status=up&msg=OK

      RESTIC_REPOSITORY_app: s3:https://s3.us-east-1.amazonaws.com/my-bucket/app
      RESTIC_PASSWORD_app: a-long-random-password

      RESTIC_REPOSITORY_db: s3:https://s3.us-east-1.amazonaws.com/my-bucket/db
      RESTIC_PASSWORD_db: another-long-random-password
      RESTIC_EXCLUDE_db: |
        *.tmp
        cache/
    volumes:
      - ./app-data:/data/app
      - ./db-data:/data/db
```

Each directory under `/data` (`app` and `db` here) needs its own `RESTIC_REPOSITORY_<name>` and `RESTIC_PASSWORD_<name>`.

### One-shot restore before other services start

With the default `INTERVAL=-1`, the container runs one restore/backup pass and exits. You can use this to make sure data is restored before your application starts:

```yaml
services:
  restore:
    image: reflectivecode/docker-restic
    environment:
      # ...credentials and per-directory variables...
    volumes:
      - app-data:/data/app

  app:
    image: my-app
    depends_on:
      restore:
        condition: service_completed_successfully
    volumes:
      - app-data:/var/lib/app
```

## Configuration

### Global environment variables

| Variable | Default | Description |
| --- | --- | --- |
| `AWS_ACCESS_KEY_ID` | — | **Required.** Access key for the S3-compatible bucket. |
| `AWS_SECRET_ACCESS_KEY` | — | **Required.** Secret key for the S3-compatible bucket. |
| `INTERVAL` | `-1` | Seconds to sleep between passes. `-1` runs a single pass and exits. |
| `PUSH_URL` | — | URL called with `curl` after each pass. `&time=<milliseconds>` is appended, so the URL must already contain a query string (`?...`). |
| `RESTIC_EXCLUDE` | — | Newline-separated exclude patterns applied to every directory, in addition to `RESTIC_EXCLUDE_<name>`. |
| `RESTIC_KEEP_WITHIN` | `1d` | Keep all snapshots within this period. |
| `RESTIC_KEEP_WITHIN_HOURLY` | `7d` | Keep the latest snapshot of each hour within this period. |
| `RESTIC_KEEP_WITHIN_DAILY` | `90d` | Keep the latest snapshot of each day within this period. |
| `RESTIC_COMPRESSION` | `max` | Restic compression level (`auto`, `off`, `max`). |
| `HEALTH_TIMEOUT` | `5` | Extra minutes, beyond `INTERVAL`, before a pass is considered overdue by the health check. |
| `HEALTH_FLAG` | `.health` | File touched after each pass (relative to the working directory). |
| `HEALTH_ERRORS` | `.health_errors` | Directory holding one marker file per failed directory. |
| `IDEMPOTENCE_FLAG` | `.restic_repo` | Marker file written inside each backed-up directory. See [How it works](#how-it-works). |

Any other environment variable restic understands (such as `AWS_DEFAULT_REGION` or `RESTIC_CACHE_DIR`) is passed through to restic.

### Per-directory environment variables

Replace `<name>` with the subdirectory name.

| Variable | Required | Description |
| --- | --- | --- |
| `RESTIC_REPOSITORY_<name>` | Yes | Restic repository, for example `s3:https://s3.amazonaws.com/bucket/path`. |
| `RESTIC_PASSWORD_<name>` | Yes | Password used to encrypt the repository. **If you lose it, the backup cannot be recovered.** |
| `RESTIC_EXCLUDE_<name>` | No | Newline-separated exclude patterns in restic's `--exclude-file` format. |
| `RESTIC_KEEP_WITHIN_<name>` | No | Overrides `RESTIC_KEEP_WITHIN` for this directory. |
| `RESTIC_KEEP_WITHIN_HOURLY_<name>` | No | Overrides `RESTIC_KEEP_WITHIN_HOURLY` for this directory. |
| `RESTIC_KEEP_WITHIN_DAILY_<name>` | No | Overrides `RESTIC_KEEP_WITHIN_DAILY` for this directory. |

Directories containing a `CACHEDIR.TAG` file are also skipped (restic's `--exclude-caches`).

## How it works

The image is Alpine Linux with `restic`, `curl`, `jq`, and `tini` installed. `tini` is PID 1 and runs [`run-root.sh`](scripts/run-root.sh), which calls [`backup.sh`](scripts/backup.sh) for each directory.

### Startup

1. Health state is reset (`.health` is removed, `.health_errors/` is emptied).
2. Every subdirectory is checked for its required `RESTIC_REPOSITORY_<name>` and `RESTIC_PASSWORD_<name>` variables. If any are missing, the container exits before touching any data.
3. An exclude file (`exclude_<name>`) is written to the working directory for each subdirectory, combining `RESTIC_EXCLUDE` and `RESTIC_EXCLUDE_<name>`.

### Each pass

For each subdirectory, one at a time:

1. **Unlock / init.** `restic unlock` removes stale locks. If the repository cannot be opened, `restic init` creates it, and the directory is marked as managed.
2. **Decide whether to restore.** If the repository has no snapshots, there is nothing to restore and the directory is marked as managed.
3. **Restore (first run only).** If the directory is *not* yet marked as managed, its contents are deleted and the `latest` snapshot is restored with `--verify`. The directory is then marked as managed.
4. **Safety check.** The marker file stores the repository URL. If it does not match the current `RESTIC_REPOSITORY_<name>`, the directory is skipped with exit code 99. This prevents backing one directory's data up into another directory's repository after a configuration change.
5. **Backup.** `restic backup` runs on the directory, excluding the marker file and the configured patterns.
6. **Retention.** `restic forget` applies the `keep-within` policy, then `restic prune --repack-small` reclaims space.

A failure in one directory is recorded in `.health_errors/<name>` and does not stop the others. After all directories are processed, `.health` is touched, `PUSH_URL` is called if set, and the container either exits (`INTERVAL=-1`) or sleeps for `INTERVAL` seconds.

### The marker file

The marker file (`.restic_repo` by default) is what makes restores happen exactly once. Its presence means "this directory is the live copy, back it up." Its absence means "this directory should be restored from the repository."

> **Warning:** if you mount a directory that already contains data but has no marker file, and its repository already has snapshots, **the local data will be deleted and replaced with the latest snapshot.** To adopt an existing directory without restoring, create the marker yourself first:
>
> ```sh
> printf "%s" "s3:https://s3.amazonaws.com/bucket/path" > /path/to/dir/.restic_repo
> ```
>
> The contents must exactly match `RESTIC_REPOSITORY_<name>`.

To force a fresh restore, stop any services using the directory, delete `.restic_repo`, and restart the container.

### Health check

The Docker health check ([`run-health.sh`](scripts/run-health.sh)) runs every 30 seconds and reports the container as healthy only when:

- `.health` was touched within the last `INTERVAL / 60 + HEALTH_TIMEOUT` minutes, and
- `.health_errors/` is empty (every directory succeeded on its most recent attempt).

The container reports unhealthy until the first pass completes.

## License

[MIT](LICENSE)
