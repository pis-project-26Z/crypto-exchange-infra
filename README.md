# crypto-exchange-infra

Everything that runs on the CI VM, described as code. The app itself lives in
[crypto-exchange](https://github.com/pis-project-26Z/crypto-exchange).

This repository is the only source of truth for the VM: to change what runs there, change this repository.

## Stacks

| Folder | What | Deployed by |
|---|---|---|
| `platform/` | Jenkins, its build agent, Nexus | hand (see below) |
| `postgres/` | the app's PostgreSQL; creates the shared `platform` network | Jenkins, on `main` |
| `monitoring/` | Prometheus, Loki, Alloy, Grafana with Discord alerts; node-exporter and cAdvisor for the VM and its containers | Jenkins, on `main` |
| `apps/crypto-exchange/` | backend and frontend; `version.env` holds the running image tag | Jenkins, on `main` |

Everything listens on `127.0.0.1` of the VM only. From your laptop, use an SSH tunnel, for example
`ssh -N -L 8090:localhost:8090 -L 9090:localhost:8080 -L 3000:localhost:3000 jenkins-vm`:

| Port on the VM | Service |
|---|---|
| 8080 | Jenkins |
| 8081 | Nexus (UI, Maven) |
| 8082 | Nexus Docker registry |
| 8090 | the app |
| 3000 | Grafana |
| 9090 | Prometheus |
| 3100 | Loki |

## How a new app version gets here

1. A merge to `main` in `crypto-exchange` builds and tests the app and pushes images
   `127.0.0.1:8082/crypto-exchange/{backend,frontend}:<commit>` to Nexus.
2. The app pipeline commits `IMAGE_TAG=<commit>` to `apps/crypto-exchange/version.env` here, straight to `main`,
   with the deploy key `Jenkins: deploy version bumps` (the only actor allowed to skip review).
3. Jenkins notices the new commit (it scans this repository every minute) and the `Deploy` stage applies all stacks.
   Stacks that did not change are left alone; monitoring restarts only when its own files change.

Every deployment that changes a container is reported on Discord by `scripts/report.sh`: old → new image tags,
restarted, started and stopped containers, and a link to the build or the GitHub comparison. Failures are always reported.

To roll back, revert the deploy commit. To see what ran when: `git log apps/crypto-exchange/version.env`.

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

Plugins that Jenkins needs on top of those already in its volume are listed in `platform/plugins.txt`
and installed into the image; Jenkins copies them into `jenkins_home` only when they are missing there.

Image versions are pinned, so nothing changes without a commit. Renovate opens pull requests with new versions
(`renovate.json`, shared settings in `renovate/default.json`).

`platform/.env` (not in git, see `platform/.env.example`) holds the agent's `JENKINS_SECRET`, the Jenkins API token
that `update.sh` uses to see running builds, and the Discord webhook.

## Secrets

None in this repository. Jenkins credentials used by the pipeline: `crypto-exchange-db-password`,
`crypto-exchange-grafana-password`, `crypto-exchange-discord-webhook`, `nexus-creds`; the app pipeline uses
`infra-repo-deploy-key` to push version bumps.
