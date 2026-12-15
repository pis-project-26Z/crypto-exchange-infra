// Applies the stacks in this repository to the CI VM. Branches and PRs are only validated; main is deployed.
pipeline {
    agent {
        docker {
            // Has the compose plugin; works on the VM's Docker through its socket (110 is the docker group on the VM)
            image 'docker:29-cli'
            args '--entrypoint= -v /var/run/docker.sock:/var/run/docker.sock --group-add 110'
        }
    }

    options {
        buildDiscarder(logRotator(numToKeepStr: '30'))
        disableConcurrentBuilds()
        timestamps()
        timeout(time: 20, unit: 'MINUTES')
    }

    environment {
        DOCKER_CONFIG = "${WORKSPACE}/.docker"
        REGISTRY = '127.0.0.1:8082'
    }

    stages {
        stage('Validate') {
            environment {
                DB_PASSWORD = 'validate-only'
                JENKINS_SECRET = 'validate-only'
            }
            steps {
                sh '''
                    docker compose --file platform/compose.yaml config --quiet
                    docker compose --file postgres/compose.yaml config --quiet
                    docker compose --file monitoring/compose.yaml config --quiet
                    for env in prod dev; do
                        docker compose --project-name crypto-exchange-$env --file apps/crypto-exchange/compose.yaml --env-file apps/crypto-exchange/$env.env config --quiet
                    done
                    sh -n postgres/ensure-database.sh
                    sh -n postgres/ensure-backup-role.sh
                    if command -v bash >/dev/null 2>&1; then
                        bash -n postgres/backup.sh
                        bash -n postgres/restore.sh
                    fi
                '''
            }
        }

        stage('Deploy') {
            when {
                branch 'main'
            }
            environment {
                DB_PASSWORD = credentials('crypto-exchange-db-password')
                DEV_DB_PASSWORD = credentials('crypto-exchange-dev-db-password')
                BACKUP_ENV_FILE = credentials('crypto-exchange-backup-env')
                GRAFANA_ADMIN_PASSWORD = credentials('crypto-exchange-grafana-password')
                DISCORD_WEBHOOK_URL = credentials('crypto-exchange-discord-webhook')
                NEXUS = credentials('nexus-creds')
            }
            steps {
                sh '''
                    sh scripts/report.sh snapshot > .deploy-before
                    set -a
                    . "$BACKUP_ENV_FILE"
                    set +a
                    docker compose --file postgres/compose.yaml up --detach --build --wait postgres
                    sh postgres/ensure-database.sh cryptoexchange cryptoexchange
                    DB_PASSWORD="$DEV_DB_PASSWORD" sh postgres/ensure-database.sh cryptoexchange_dev cryptoexchange_dev
                    sh postgres/ensure-backup-role.sh cryptoexchange
                    docker compose --file postgres/compose.yaml up --detach --build --wait --remove-orphans

                    export MONITORING_CONFIG_HASH=$(find monitoring -type f ! -name compose.yaml | sort | xargs sha256sum | sha256sum | cut -c1-12)
                    docker compose --file monitoring/compose.yaml pull
                    docker compose --file monitoring/compose.yaml up --detach --remove-orphans

                    echo "$NEXUS_PSW" | docker login "$REGISTRY" --username "$NEXUS_USR" --password-stdin
                    for env in prod dev; do
                        if [ "$env" = dev ]; then export DB_PASSWORD="$DEV_DB_PASSWORD"; fi
                        app="docker compose --project-name crypto-exchange-$env --file apps/crypto-exchange/compose.yaml --env-file apps/crypto-exchange/$env.env"
                        $app pull
                        $app up --detach --wait --wait-timeout 300 --remove-orphans
                    done
                '''
            }
            post {
                // Discord gets what changed: old → new images and restarted containers; nothing when nothing changed
                success {
                    sh 'sh scripts/report.sh send .deploy-before ok "Infrastructure deployed at $(echo "$GIT_COMMIT" | cut -c1-7)" "$BUILD_URL"'
                }
                failure {
                    sh 'sh scripts/report.sh send .deploy-before failed "Infrastructure deploy at $(echo "$GIT_COMMIT" | cut -c1-7) failed" "${BUILD_URL}console"'
                }
            }
        }
    }
}
