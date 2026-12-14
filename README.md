# crypto-exchange-infra

Everything that runs on the CI VM, described as code. The app itself lives in
[crypto-exchange](https://github.com/pis-project-26Z/crypto-exchange).

This repository is the only source of truth for the VM: to change what runs there, change this repository.

## Stacks

| Folder | What | Deployed by |
|---|---|---|
| `platform/` | Jenkins, its build agent, Nexus | hand (see below) |
| `postgres/` | the app's PostgreSQL and its encrypted backup sidecar (`pg_dump` + `age` + `rclone`); creates the shared `platform` network | Jenkins, on `main` |
| `monitoring/` | Prometheus, Loki, Alloy, Grafana with Discord alerts; node-exporter and cAdvisor for the VM and its containers | Jenkins, on `main` |
| `apps/crypto-exchange/` | backend and frontend, once per environment; `prod.env` and `dev.env` hold each one's version, port and database | Jenkins, on `main` |

Everything listens on `127.0.0.1` of the VM only. From your laptop, use an SSH tunnel, for example
`ssh -N -L 8090:localhost:8090 -L 8091:localhost:8091 -L 8080:localhost:8080 -L 3000:localhost:3000 jenkins-vm`:

| Port on the VM | Service |
|---|---|
| 8080 | Jenkins |
| 8081 | Nexus (UI, Maven) |
| 8082 | Nexus Docker registry |
| 8090 | the app, prod |
| 8091 | the app, dev (log in as `dev@example.com` / `devpassword`) |
| 3000 | Grafana |
| 9090 | Prometheus |
| 3100 | Loki |

## How a new app version gets here

There are two environments: **dev** runs every merge to `main` of `crypto-exchange`, **prod** runs releases.
They share PostgreSQL (database and user `cryptoexchange` for prod, `cryptoexchange_dev` for dev, created by
`postgres/ensure-database.sh`; each user can connect only to its own database) and are told apart in Prometheus
and Grafana by the label `env`.

1. A merge to `main` in `crypto-exchange` builds and tests the app and pushes images
   `127.0.0.1:8082/crypto-exchange/{backend,frontend}:<version>` to Nexus, where the version is `git describe`
   (`1.2.0-5-gabc1234`). A release tag `v1.3.0` builds `:1.3.0`.
2. The app pipeline sets `IMAGE_TAG=<version>` in `apps/crypto-exchange/dev.env` (main) or `prod.env` (tag) here,
   straight to `main`, with the deploy key `Jenkins: deploy version bumps` (the only actor allowed to skip review).
3. Jenkins notices the new commit (it scans this repository every minute) and the `Deploy` stage applies all stacks.
   Stacks that did not change are left alone; monitoring restarts only when its own files change.

Every deployment that changes a container is reported on Discord by `scripts/report.sh`: old → new image tags,
restarted, started and stopped containers, and a link to the build or the GitHub comparison. Failures are always reported.

To roll back, revert the deploy commit. To see what ran when: `git log apps/crypto-exchange/prod.env`.

Note: compose stops the old containers before it starts the new ones, so a version that does not start
leaves the app down until it is reverted. The build turns red when that happens.

## Changing the platform (Jenkins, agent, Nexus)

Jenkins cannot restart itself in the middle of its own build, so the VM applies `platform/` itself:
cron runs `platform/update.sh` every 5 minutes from the checkout in `/srv/crypto-exchange-infra`.
When `platform/` changed on `main`, it waits until Jenkins has no running or queued builds,
runs `docker compose up --build`, checks that Jenkins and Nexus answer and reports the result on Discord.
A version that fails is not retried; push a fix. Log: `~/platform-update.log` on the VM.

Cron entry (user `mkielak1`):

```
*/5 * * * * /srv/crypto-exchange-infra/platform/update.sh >> $HOME/platform-update.log 2>&1
```

Image versions are pinned, so nothing changes without a commit. Renovate opens pull requests with new versions
(`renovate.json`, shared settings in `renovate/default.json`).

`platform/.env` (not in git, see `platform/.env.example`) holds the agent's `JENKINS_SECRET`, the Jenkins API token
that `update.sh` uses to see running builds, and the Discord webhook.

## PostgreSQL Backups & Disaster Recovery (3-2-1)

Production PostgreSQL (`cryptoexchange`) is backed up daily at `03:00 UTC` by the hardened, non-root `postgres-backup` sidecar in `postgres/compose.yaml`:

- **Read-only access:** connects as dedicated role `backup_reader` (`pg_read_all_data` + `CONNECT` only, provisioned by `postgres/ensure-backup-role.sh`) via an ephemeral `0600` `PGPASSFILE` in `tmpfs`.
- **Zero-knowledge encryption:** `pg_dump -Fc --compress=zstd` writes plaintext strictly to RAM (`/tmp` `tmpfs`), verifies the archive with `pg_restore --list`, encrypts asymmetrically with the `age` **public key** (`age -r`), writes `.dump.age` + `.sha256`, and immediately removes the plaintext dump. The private key **never** touches the VM or Git.
- **Local retention:** count-based rotation keeps the latest **3 daily** + **1 weekly (Sunday)** encrypted archives on volume `crypto-exchange_postgres-backups`.
- **Off-site S3 (`rclone copyto`):** when `OFFSITE_S3_BUCKET` and S3 credentials are configured in `crypto-exchange-backup-env`, archives are uploaded append-only (`no_check_bucket=true`, no `delete`/`sync`) to any S3-compatible bucket (Cloudflare R2, Backblaze B2, MinIO). Use a write-only (`PutObject`) token and bucket-side Lifecycle Rules (e.g. 30-day expiry) + optional Object Lock (WORM).
- **Monitoring & alerts:** `backup.sh` exports atomic Prometheus metrics (`pg_backup_*`) to `node-exporter`'s textfile collector. Grafana monitors `PostgreSQL Backup Failed`, `PostgreSQL Backup Stale (>26h)`, and `PostgreSQL Off-site Backup Failed` (all routed to Discord), and displays backup status in the *VM and containers* dashboard.

### One-time setup (Jenkins Credential `crypto-exchange-backup-env`)

1. Generate an `age` keypair on your own machine (keep `backup-private.key` offline in a password manager):
   ```bash
   age-keygen -o backup-private.key
   ```
2. Create a Jenkins **Secret file** credential with ID `crypto-exchange-backup-env` using `postgres/backup.env.example` as a template (set a strong `BACKUP_DB_PASSWORD`, paste the `age1...` public key into `AGE_PUBLIC_KEY`, and optionally fill in Cloudflare R2 / Backblaze B2 S3 settings).

### Manual backup & restore drill

```bash
# Trigger an immediate encrypted backup on the VM:
docker exec postgres-backup /usr/local/bin/backup.sh

# Safe restore drill into a temporary database (never modifies prod):
postgres/restore.sh --verify-only --file /path/to/backup.dump.age --key /path/to/backup-private.key

# Full disaster recovery overwrite into prod:
postgres/restore.sh --file /path/to/backup.dump.age --key /path/to/backup-private.key --database cryptoexchange --confirm-overwrite
```

## Secrets

None in this repository. Jenkins credentials used by the pipeline: `crypto-exchange-db-password`,
`crypto-exchange-dev-db-password`, `crypto-exchange-backup-env`, `crypto-exchange-grafana-password`,
`crypto-exchange-discord-webhook`, `nexus-creds`; the app pipeline uses `infra-repo-deploy-key` to push version bumps.
