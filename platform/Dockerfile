FROM jenkins/jenkins:2.580.3-lts-jdk25
COPY --from=docker:29.10.1-cli /usr/local/bin/docker /usr/local/bin/docker

COPY plugins.txt /usr/share/jenkins/ref/plugins.txt
RUN jenkins-plugin-cli --plugin-file /usr/share/jenkins/ref/plugins.txt
