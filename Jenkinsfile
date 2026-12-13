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
                IMAGE_TAG = 'validate-only'
            }
            steps {
                sh '''
                    docker compose --file platform/compose.yaml config --quiet
                    docker compose --file postgres/compose.yaml config --quiet
                    docker compose --file monitoring/compose.yaml config --quiet
                    docker compose --file apps/crypto-exchange/compose.yaml --env-file apps/crypto-exchange/version.env config --quiet
                '''
            }
        }

        stage('Deploy') {
            when {
                branch 'main'
            }
            environment {
                DB_PASSWORD = credentials('crypto-exchange-db-password')
                GRAFANA_ADMIN_PASSWORD = credentials('crypto-exchange-grafana-password')
                DISCORD_WEBHOOK_URL = credentials('crypto-exchange-discord-webhook')
                NEXUS = credentials('nexus-creds')
            }
            steps {
                sh '''
                    sh scripts/report.sh snapshot > .deploy-before
                    docker compose --file postgres/compose.yaml up --detach --wait

                    export MONITORING_CONFIG_HASH=$(find monitoring -type f ! -name compose.yaml | sort | xargs sha256sum | sha256sum | cut -c1-12)
                    docker compose --file monitoring/compose.yaml pull
                    docker compose --file monitoring/compose.yaml up --detach --remove-orphans

                    echo "$NEXUS_PSW" | docker login "$REGISTRY" --username "$NEXUS_USR" --password-stdin
                    docker compose --file apps/crypto-exchange/compose.yaml --env-file apps/crypto-exchange/version.env pull
                    docker compose --file apps/crypto-exchange/compose.yaml --env-file apps/crypto-exchange/version.env up --detach --wait --wait-timeout 300 --remove-orphans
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
