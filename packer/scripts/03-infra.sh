#!/bin/bash
# 03-infra.sh: MySQL 8.0, nginx, Redis, Firestore emulator, goaws, Cloud Tasks emulator
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

echo "==> Installing MySQL 8.0..."
apt-get install -y -qq mysql-server
# An upgrade resets root's login to auth_socket; MySQL changes only with a new image.
apt-mark hold mysql-server mysql-server-8.0 mysql-server-core-8.0 mysql-client-8.0 mysql-client-core-8.0 > /dev/null

echo "==> Configuring MySQL..."
cat > /etc/mysql/mysql.conf.d/fxa.cnf <<'MYCNF'
[mysqld]
bind-address = 127.0.0.1
default-authentication-plugin = mysql_native_password
# FxA uses utf8mb4
character-set-server = utf8mb4
collation-server = utf8mb4_bin
# Cap buffer pool to prevent MySQL from consuming too much RAM on 8GB VMs
innodb_buffer_pool_size = 256M
MYCNF

systemctl start mysql

echo "==> Creating FxA databases..."
mysql -u root <<'SQL'
CREATE DATABASE IF NOT EXISTS fxa;
CREATE DATABASE IF NOT EXISTS fxa_profile;
CREATE DATABASE IF NOT EXISTS fxa_oauth;
CREATE DATABASE IF NOT EXISTS pushbox;

-- Ensure root can connect without password from localhost
ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY '';
FLUSH PRIVILEGES;
SQL

systemctl stop mysql
systemctl enable mysql

echo "==> Installing nginx..."
apt-get install -y -qq nginx
systemctl disable nginx  # managed by fxa-start, not systemd
systemctl stop nginx 2>/dev/null || true

echo "==> Installing Redis..."
apt-get install -y -qq redis-server

sed -i 's/^bind .*/bind 127.0.0.1/' /etc/redis/redis.conf
sed -i 's/^protected-mode yes/protected-mode no/' /etc/redis/redis.conf
systemctl enable redis-server

echo "==> Installing Java (for Firestore emulator)..."
apt-get install -y -qq default-jre-headless

echo "==> Installing Firebase CLI (for Firestore emulator)..."
npm install -g firebase-tools

mkdir -p /opt/firestore
cat > /opt/firestore/firebase.json <<'FIREBASE'
{
  "emulators": {
    "firestore": {
      "host": "127.0.0.1",
      "port": 9090
    },
    "ui": {
      "enabled": false
    }
  }
}
FIREBASE

cat > /etc/systemd/system/firestore-emulator.service <<'UNIT'
[Unit]
Description=Firebase Firestore Emulator
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/firestore
# env, not a fixed path: NodeSource npm puts firebase in /usr/bin, the Tart base in /usr/local/bin.
ExecStart=/usr/bin/env firebase emulators:start --only firestore --project fxa-dev
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

systemctl enable firestore-emulator

echo "==> Installing goaws..."
# v1.1.x are retracted upstream, so v0.5.4 is the newest real release.
GOAWS_VERSION="v0.5.4"
ARCH=$(dpkg --print-architecture)

# goaws has no official ARM64 binaries: build it from source with Go.
apt-get install -y -qq golang-go 2>/dev/null || true

if ! command -v go &>/dev/null; then
  echo "ERROR: Go not available, cannot build goaws." >&2
  exit 1
fi

echo "==> Building goaws ${GOAWS_VERSION} from source..."
GOPATH=/tmp/gopath go install "github.com/Admiral-Piett/goaws/app/cmd@${GOAWS_VERSION}"

# go install names the binary after its package dir, so it lands as 'cmd'.
install -m 755 /tmp/gopath/bin/cmd /usr/local/bin/goaws

mkdir -p /opt/goaws
cat > /opt/goaws/goaws.yaml <<'GOAWSCFG'
Local:
  Host: 127.0.0.1
  Port: 4100
  Region: us-east-1
  AccountId: "000000000000"
  LogToFile: false
  QueueAttributeDefaults:
    VisibilityTimeout: 30
    ReceiveMessageWaitTimeSeconds: 0
  Queues:
    - Name: fxa-account-change-queue
    - Name: fxa-email-bounce-queue
    - Name: fxa-email-complaint-queue
  Topics:
    - Name: fxa-account-change
      Subscriptions:
        - QueueName: fxa-account-change-queue
          Protocol: sqs
          Raw: true
GOAWSCFG

cat > /etc/systemd/system/goaws.service <<'UNIT'
[Unit]
Description=GoAWS SNS/SQS Emulator
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/goaws
ExecStart=/usr/local/bin/goaws
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT

if [ -f /usr/local/bin/goaws ]; then
  systemctl enable goaws
fi

echo "==> Installing Cloud Tasks emulator..."
# The auth server's dev.json sets useLocalEmulator=true, so its Cloud Tasks client connects to localhost:8123: without the emulator, accountDestroy returns 500 after it deletes the account.
CLOUD_TASKS_VERSION="1.2.0"
CLOUD_TASKS_URL="https://github.com/aertje/cloud-tasks-emulator/releases/download/v${CLOUD_TASKS_VERSION}/cloud-tasks-emulator-v${CLOUD_TASKS_VERSION}-linux-${ARCH}.tar.gz"
if curl -sfL "$CLOUD_TASKS_URL" -o /tmp/cloud-tasks-emulator.tar.gz; then
  tar xzf /tmp/cloud-tasks-emulator.tar.gz -C /tmp
  mv /tmp/cloud-tasks-emulator /usr/local/bin/cloud-tasks-emulator
  chmod +x /usr/local/bin/cloud-tasks-emulator
  rm -f /tmp/cloud-tasks-emulator.tar.gz
  echo "==> Cloud Tasks emulator installed."
else
  echo "WARN: Failed to download cloud-tasks-emulator. accountDestroy may fail."
fi

echo "==> Setting up Pub/Sub emulator config..."
# No install here: port 8085 is reserved for the Pub/Sub emulator.

echo "==> Infrastructure installed."
echo "  MySQL:     localhost:3306 (databases: fxa, fxa_profile, fxa_oauth, pushbox)"
echo "  Redis:     localhost:6379"
echo "  Firestore: localhost:9090"
echo "  goaws:     localhost:4100"
echo "  CloudTasks: localhost:8123 (started by fxa-start)"
