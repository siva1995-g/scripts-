#!/usr/bin/env bash
# ==============================================================================
# install.sh (v2) - DevOps toolchain for Amazon Linux 2023
# Installs: /tmp resize, swap, Java 17 + Java 21 (Corretto), Git, Docker
#           (+Compose), Maven, Jenkins (runs on Java 21), SonarQube (in Docker)
# Run as root:   sudo bash install.sh
# Safe to run again: finished steps are skipped.
# ==============================================================================
set -Eeuo pipefail

# ------------------------------ SETTINGS (edit) -------------------------------
TMP_SIZE="2g"                       # size of /tmp (tmpfs)
CREATE_SWAP="yes"                   # add a swap file when RAM is under 7 GB
SWAP_SIZE_MB="2048"
MAVEN_VERSION="3.9.11"              # check the latest 3.9.x at maven.apache.org
SONARQUBE_IMAGE="sonarqube:community"   # check tags on hub.docker.com/_/sonarqube
JENKINS_PORT="8080"                 # change if Tomcat already uses 8080
SONARQUBE_PORT="9000"
INSTALL_COMPOSE="yes"               # Docker Compose plugin
JENKINS_DOCKER_ACCESS="yes"         # lets Jenkins run docker (root-equivalent!)
RUN_SYSTEM_UPDATE="yes"             # dnf upgrade first
DOCKER_USER="${SUDO_USER:-ec2-user}"  # user added to the docker group
# ------------------------------------------------------------------------------

JENKINS_OK=0
JENKINS_JAVA_HOME=""

info() { echo -e "\n\033[1;32m==> $*\033[0m"; }
warn() { echo -e "\033[1;33m[WARN] $*\033[0m"; }
die()  { echo -e "\033[1;31m[ERROR] $*\033[0m" >&2; exit 1; }
trap 'die "Script failed at line $LINENO. Fix the problem and run it again."' ERR

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash install.sh"
# shellcheck disable=SC1091
source /etc/os-release
[[ "${ID:-}" == "amzn" && "${VERSION_ID:-}" == "2023" ]] || die "This script is for Amazon Linux 2023 only."

# ------------------------------------------------------------------------------
step_tmp() {
  info "Resizing /tmp to ${TMP_SIZE}"
  if findmnt -no FSTYPE /tmp 2>/dev/null | grep -qx tmpfs; then
    mount -o remount,size="${TMP_SIZE}" /tmp
    # keep the size after a reboot
    mkdir -p /etc/systemd/system/tmp.mount.d
    cat > /etc/systemd/system/tmp.mount.d/override.conf <<EOF
[Mount]
Options=mode=1777,strictatime,nosuid,nodev,size=${TMP_SIZE},nr_inodes=1m
EOF
    systemctl daemon-reload
    df -h /tmp
  else
    warn "/tmp is not a tmpfs mount, so it was not resized."
  fi
}

step_swap() {
  [[ "$CREATE_SWAP" == "yes" ]] || return 0
  info "Checking swap"
  if swapon --show | grep -q .; then
    echo "Swap already present, skipping."
    return 0
  fi
  local mem_mb; mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
  if (( mem_mb >= 7000 )); then
    echo "${mem_mb} MB RAM is enough, no swap needed."
    return 0
  fi
  echo "Creating ${SWAP_SIZE_MB} MB swap file (RAM is ${mem_mb} MB)..."
  dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_SIZE_MB" status=none
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile swap swap defaults 0 0' >> /etc/fstab
  free -m
}

step_base() {
  if [[ "$RUN_SYSTEM_UPDATE" == "yes" ]]; then
    info "Updating system packages"
    dnf -y upgrade --refresh
  fi
  info "Installing base tools (curl-minimal is already present, so curl is not installed)"
  dnf -y install git tar gzip unzip wget jq fontconfig findutils
}

step_java() {
  info "Installing Java 17 (your default) and Java 21 (for Jenkins)"
  dnf -y install java-17-amazon-corretto-devel java-21-amazon-corretto-headless

  local j17 j21
  j17="$(find /usr/lib/jvm -maxdepth 3 -path '*java-17-amazon-corretto*/bin/javac' | head -1)"
  j21="$(find /usr/lib/jvm -maxdepth 3 -path '*java-21-amazon-corretto*/bin/java' | head -1)"
  [[ -n "$j17" ]] || die "Java 17 was not found after install."
  [[ -n "$j21" ]] || die "Java 21 was not found after install."

  JAVA17_HOME="$(dirname "$(dirname "$(readlink -f "$j17")")")"
  JENKINS_JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$j21")")")"

  # keep Java 17 as the system default
  alternatives --set java  "${JAVA17_HOME}/bin/java"  2>/dev/null || true
  alternatives --set javac "${JAVA17_HOME}/bin/javac" 2>/dev/null || true

  cat > /etc/profile.d/java.sh <<EOF
export JAVA_HOME=${JAVA17_HOME}
export PATH=\$JAVA_HOME/bin:\$PATH
EOF
  echo "System Java : ${JAVA17_HOME}"
  echo "Jenkins Java: ${JENKINS_JAVA_HOME}"
  "${JAVA17_HOME}/bin/java" -version
}

step_docker() {
  info "Installing Docker"
  dnf -y install docker
  systemctl enable --now docker
  if id "$DOCKER_USER" &>/dev/null; then
    usermod -aG docker "$DOCKER_USER"
    echo "User '$DOCKER_USER' added to the docker group (log out and in again to use it)."
  fi
  if [[ "$INSTALL_COMPOSE" == "yes" ]]; then
    local plugin=/usr/local/lib/docker/cli-plugins/docker-compose
    if [[ ! -x "$plugin" ]]; then
      info "Installing Docker Compose plugin"
      mkdir -p "$(dirname "$plugin")"
      curl -fSL "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m)" -o "$plugin"
      chmod +x "$plugin"
    fi
    docker compose version
  fi
  docker --version
}

step_maven() {
  info "Installing Maven ${MAVEN_VERSION}"
  if [[ -x /opt/maven/bin/mvn ]] && /opt/maven/bin/mvn -v 2>/dev/null | grep -q "Apache Maven ${MAVEN_VERSION}"; then
    echo "Maven ${MAVEN_VERSION} is already installed, skipping."
  else
    local base="https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries"
    local tgz="apache-maven-${MAVEN_VERSION}-bin.tar.gz"
    local work; work="$(mktemp -d)"
    curl -fsSL -o "${work}/${tgz}" "${base}/${tgz}"
    curl -fsSL -o "${work}/${tgz}.sha512" "${base}/${tgz}.sha512"
    ( cd "$work" && echo "$(awk '{print $1}' "${tgz}.sha512")  ${tgz}" | sha512sum -c - )
    rm -rf "/opt/apache-maven-${MAVEN_VERSION}"
    tar -xzf "${work}/${tgz}" -C /opt
    ln -sfn "/opt/apache-maven-${MAVEN_VERSION}" /opt/maven
    rm -rf "$work"
  fi
  ln -sfn /opt/maven/bin/mvn /usr/local/bin/mvn
  cat > /etc/profile.d/maven.sh <<'EOF'
export M2_HOME=/opt/maven
export PATH=$M2_HOME/bin:$PATH
EOF
  mvn -v
}

step_jenkins() {
  info "Installing Jenkins (LTS)"
  curl -fsSL -o /etc/yum.repos.d/jenkins.repo https://pkg.jenkins.io/redhat-stable/jenkins.repo
  # import the signing key named in the repo file (so the key year is never hard-coded)
  grep -m1 '^gpgkey=' /etc/yum.repos.d/jenkins.repo | cut -d= -f2- | xargs -r rpm --import || true
  dnf -y install jenkins

  # Run Jenkins on Java 21 and on the chosen port
  mkdir -p /etc/systemd/system/jenkins.service.d
  cat > /etc/systemd/system/jenkins.service.d/override.conf <<EOF
[Service]
Environment="JAVA_HOME=${JENKINS_JAVA_HOME}"
Environment="JENKINS_JAVA_CMD=${JENKINS_JAVA_HOME}/bin/java"
Environment="JENKINS_PORT=${JENKINS_PORT}"
EOF

  if [[ "$JENKINS_DOCKER_ACCESS" == "yes" ]]; then
    usermod -aG docker jenkins
  fi

  systemctl daemon-reload
  systemctl enable jenkins
  systemctl restart jenkins || true     # a failure here must not stop the script

  echo "Waiting for Jenkins to start (up to 2 minutes)..."
  local state
  for _ in $(seq 1 40); do
    state="$(systemctl is-active jenkins || true)"
    if [[ "$state" == "active" ]]; then JENKINS_OK=1; break; fi
    if [[ "$state" == "failed" ]]; then break; fi
    sleep 3
  done

  if (( JENKINS_OK )); then
    for _ in $(seq 1 30); do
      [[ -s /var/lib/jenkins/secrets/initialAdminPassword ]] && break
      sleep 2
    done
  else
    warn "Jenkins did not start. Last log lines:"
    journalctl -u jenkins -n 30 --no-pager || true
    warn "The rest of the install will continue. Fix Jenkins afterwards (see the notes at the end)."
  fi
}

step_sonarqube() {
  info "Preparing the system for SonarQube"
  cat > /etc/sysctl.d/99-sonarqube.conf <<EOF
vm.max_map_count=524288
fs.file-max=131072
EOF
  sysctl --system >/dev/null

  local mem_mb; mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
  if (( mem_mb < 3500 )); then
    warn "Only ${mem_mb} MB RAM found. SonarQube needs about 4 GB; use a t3.medium or larger."
  fi

  info "Starting SonarQube in Docker (${SONARQUBE_IMAGE})"
  if docker ps -a --format '{{.Names}}' | grep -qx sonarqube; then
    docker start sonarqube >/dev/null || true
    echo "Container 'sonarqube' already exists, started it."
  else
    docker pull "$SONARQUBE_IMAGE"
    docker run -d --name sonarqube --restart unless-stopped \
      -p "${SONARQUBE_PORT}:9000" \
      --ulimit nofile=131072:131072 --ulimit nproc=8192:8192 \
      -v sonarqube_data:/opt/sonarqube/data \
      -v sonarqube_extensions:/opt/sonarqube/extensions \
      -v sonarqube_logs:/opt/sonarqube/logs \
      "$SONARQUBE_IMAGE"
  fi
}

summary() {
  local token ip
  token="$(curl -s -m 3 -X PUT http://169.254.169.254/latest/api/token \
           -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' || true)"
  ip="$(curl -s -m 3 -H "X-aws-ec2-metadata-token: ${token}" \
        http://169.254.169.254/latest/meta-data/public-ipv4 || true)"
  ip="${ip:-YOUR-SERVER-IP}"

  info "Installed versions"
  "${JAVA17_HOME}/bin/java" -version 2>&1 | head -1
  mvn -v | head -1
  git --version
  docker --version
  echo "jenkins  : $(systemctl is-active jenkins || true)"
  docker ps --filter name=sonarqube --format 'sonarqube: {{.Status}}'

  echo
  echo "================================ DONE ================================"
  if (( JENKINS_OK )); then
    echo "Jenkins   : http://${ip}:${JENKINS_PORT}"
    echo "  First admin password: $(cat /var/lib/jenkins/secrets/initialAdminPassword 2>/dev/null || echo '(sudo cat /var/lib/jenkins/secrets/initialAdminPassword)')"
  else
    echo "Jenkins   : NOT RUNNING. Check the reason with:"
    echo "  journalctl -xeu jenkins.service -n 50 --no-pager"
    echo "  free -m ; ss -ltnp | grep ${JENKINS_PORT}"
    echo "  then: systemctl restart jenkins"
  fi
  echo
  echo "SonarQube : http://${ip}:${SONARQUBE_PORT}   (takes 1-2 minutes to start)"
  echo "  Default login: admin / admin  (you must change it at first login)"
  echo
  echo "Next steps:"
  echo "  1. AWS Security Group: allow ports ${JENKINS_PORT} and ${SONARQUBE_PORT} from YOUR IP only."
  echo "  2. Log out and in again so the docker group and JAVA_HOME/Maven paths apply."
  echo "======================================================================="
}

step_tmp
step_swap
step_base
step_java
step_docker
step_maven
step_jenkins
step_sonarqube
summary
(( JENKINS_OK )) || exit 1
