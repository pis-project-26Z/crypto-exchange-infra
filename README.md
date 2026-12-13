# crypto-exchange-infra

Everything that runs on the CI VM, described as code. The app itself lives in
[crypto-exchange](https://github.com/pis-project-26Z/crypto-exchange).

This repository is the only source of truth for the VM: to change what runs there, change this repository.

## Stacks

| Folder | What | Deployed by |
|---|---|---|
| `platform/` | Jenkins, its build agent, Nexus | hand (see below) |
| `postgres/` | the app's PostgreSQL; creates the shared `platform` network | Jenkins, on `main` |
| `monitoring/` | Prometheus, Loki, Alloy, Grafana with Discord alerts | Jenkins, on `main` |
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

To roll back, revert the deploy commit. To see what ran when: `git log apps/crypto-exchange/version.env`.

Note: compose stops the old containers before it starts the new ones, so a version that does not start
leaves the app down until it is reverted. The build turns red when that happens.

## Changing the platform (Jenkins, agent, Nexus)

Jenkins cannot restart itself in the middle of its own build, so `platform/` is applied by hand on the VM,
from the checkout in `/srv/crypto-exchange-infra`:

```bash
cd /srv/crypto-exchange-infra && git pull
docker compose --file platform/compose.yaml up --detach --build
```

`platform/.env` (not in git, see `platform/.env.example`) holds the agent's `JENKINS_SECRET` from
Manage Jenkins → Nodes → docker-agent.

## Secrets

None in this repository. Jenkins credentials used by the pipeline: `crypto-exchange-db-password`,
`crypto-exchange-grafana-password`, `crypto-exchange-discord-webhook`, `nexus-creds`; the app pipeline uses
`infra-repo-deploy-key` to push version bumps.
