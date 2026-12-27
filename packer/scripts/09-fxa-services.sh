#!/bin/bash
set -euo pipefail

echo "==> Installing FxA service launcher..."

cat > /usr/local/bin/fxa-start <<'FXASTART'
#!/bin/bash
# fxa-start — Start FxA application services in the sandbox VM
#
# Usage:
#   fxa-start              Start all FxA services
#   fxa-start --if-changed The same, or nothing when the running stack answers and runs this tree
#   fxa-start --status     Show service status
#   fxa-start --stop       Stop all FxA services
#
# Infrastructure is started at boot. This script starts the Node.js
# application services.
set -euo pipefail

log() { echo "[fxa-start] $(date '+%H:%M:%S') $*"; }

if [ ! -f /etc/agent-env.sh ]; then
  echo "ERROR: /etc/agent-env.sh not found. Is this a sandbox VM?" >&2
  exit 1
fi

source /etc/agent-env.sh

# Detect VM IP for URL configuration
VM_IP=$(hostname -I | awk '{print $1}')
VM_IP=${VM_IP:-localhost}

if [ ! -d /workspace/packages ]; then
  echo "ERROR: /workspace not mounted. Start VM with workspace directory." >&2
  exit 1
fi

cd /workspace

# ── Subcommands ──

case "${1:-}" in
  --status)
    pm2 list 2>/dev/null || echo "PM2 not running"
    exit 0
    ;;
  --stop)
    log "Stopping FxA services..."
    pm2 kill 2>/dev/null || true
    # Stop nginx reverse proxy if running
    if [ -f /tmp/nginx.pid ]; then
      nginx -c /tmp/fxa-proxy.conf -s stop 2>/dev/null || true
    fi
    log "Done."
    exit 0
    ;;
esac

MINIMAL=false

# The tree that the stack runs: the commit, and the tracked files that differ from it.
STAMP=/tmp/fxa-start.stamp
tree_id() { local h d; h="$(git rev-parse HEAD 2>/dev/null)" && d="$(git diff HEAD 2>/dev/null | sha256sum)" && echo "$h $d"; }
answers() { curl -sf -m 5 -o /dev/null http://localhost:9000/__heartbeat__ && curl -sf -m 5 -o /dev/null http://localhost:3030/; }
# A Firecracker sandbox restores with the stack up. A secret file that came after it needs a restart: 123done's its own alone, any other the full start.
if [ "${1:-}" = --if-changed ] && [ -s "$STAMP" ] && [ "$(cat "$STAMP")" = "$(tree_id)" ] && answers; then
  new="$(find .env secrets.env secrets.json packages/*/.env packages/*/secrets.json packages/*/config packages/*/src/config packages/*/server/config \
    libs/shared/db/mysql/account/src/.env -maxdepth 1 -type f -cnewer "$STAMP" 2>/dev/null || true)"
  if [ -z "$(grep -vx packages/123done/secrets.json <<< "$new")" ]; then
    [ -z "$new" ] || pm2 restart 123done >/dev/null 2>&1 || true
    log "FxA already runs on this tree."
    exit 0
  fi
fi
rm -f "$STAMP"

# ── Step 1: Install missing Linux-arm64 native modules ──
# The workspace node_modules were installed on macOS (darwin-arm64).
# We use npm pack to fetch the corresponding linux-arm64 binaries.
install_linux_pkg() {
  local linux_pkg="$1" darwin_pkg="$2"
  if [ -d "node_modules/${linux_pkg}" ]; then
    return 0  # already installed
  fi
  if [ ! -d "node_modules/${darwin_pkg}" ]; then
    return 0  # darwin package not present, skip
  fi
  local version
  version=$(node -p "require('./node_modules/${darwin_pkg}/package.json').version")
  log "Installing ${linux_pkg}@${version}..."
  mkdir -p "node_modules/${linux_pkg}"
  local tgz_name
  tgz_name=$(npm pack "${linux_pkg}@${version}" --pack-destination /tmp 2>/dev/null | tail -1)
  if [ -n "$tgz_name" ] && [ -f "/tmp/${tgz_name}" ]; then
    tar xzf "/tmp/${tgz_name}" -C "node_modules/${linux_pkg}" --strip-components=1
    rm -f "/tmp/${tgz_name}"
    log "Installed ${linux_pkg}@${version}"
  else
    log "WARN: Failed to install ${linux_pkg}"
  fi
}

log "Fixing platform-specific native modules for Linux..."
install_linux_pkg "@esbuild/linux-arm64" "@esbuild/darwin-arm64"
install_linux_pkg "sass-embedded-linux-arm64" "sass-embedded-darwin-arm64"
install_linux_pkg "@swc/core-linux-arm64-gnu" "@swc/core-darwin-arm64"
# Only a tree installed on macOS needs the rebuild: yarn built these on a Linux runner.
if [ -d node_modules/@esbuild/darwin-arm64 ]; then
  npm rebuild esbuild sass-embedded @swc/core 2>&1 | tail -3 || \
    log "WARN: npm rebuild had errors (non-critical, other esbuild versions in monorepo)"
fi
log "Native modules ready."

pm2 ping >/dev/null 2>&1 || true # one pm2 daemon, before two starts at once each make their own
# Settings (port 3000) — React settings UI. First: content's pages wait for its webpack build, the longest step.
# A running one keeps its build and follows the tree by itself.
if pm2 jlist 2>/dev/null | sed -n '/^\[/,$p' | jq -e '.[] | select(.name=="settings-react" and .pm2_env.status=="online")' >/dev/null 2>&1; then log "Settings already runs."
else pm2 start packages/fxa-settings/pm2.config.js 2>&1 | tail -3; fi

# Admin server (:8095). The functional-test fixtures delete every test account
# through it, so without it each spec ends in "Failed to cleanup account" even
# when the flow passed. CI=true runs the built dist, which takes far less memory
# than the nest --watch wrapper. The admin panel UI is not started: only
# tests/admin needs it and it costs much memory in dev mode; an agent working
# on the panel can `npx nx run fxa-admin-panel:start`. The Stripe client refuses
# an empty key at boot; the placeholder makes it construct, and its first call
# fails harmlessly with no subscriptions configured.
# It runs beside the other steps, and the end of this script waits for it.
log "Starting admin server..."
( export NODE_ENV=test CI=true SUBHUB_STRIPE_APIKEY="${SUBHUB_STRIPE_APIKEY:-sk_test_placeholder}"
  npx nx run fxa-admin-server:build > /tmp/admin-build.log 2>&1 \
    && npx nx run fxa-admin-server:start > /tmp/admin-start.log 2>&1 ) & admin_pid=$!

# ── Step 2: Run DB patches ──
log "Running DB patches..."
node packages/db-migrations/bin/patcher.mjs 2>&1 | tail -3 || \
  log "WARN: DB patches failed (may already be applied)"

# ── Step 3: Create nginx reverse proxy for static assets ──
# The content server proxies React routes to settings (:3000) via
# PROXY_SETTINGS=true, but does NOT proxy /static/* asset requests.
# nginx sits on :3030, routes /static/* to settings (:3000), and
# forwards everything else to the content server on :3031.
#
# The key feature is sub_filter: it rewrites VM_IP URLs in responses
# to use $host (the request's Host header). This fixes the origin
# mismatch when tests inside the VM access via localhost:
#   - From host (the VM IP): $host is the VM IP, a no-op rewrite
#   - From VM  (localhost):  $host=localhost, rewrites IP→localhost
#
# The content server keeps PUBLIC_URL=http://$VM_IP:3030 so all its
# server-side logic (sessions, cookies, redirects) works correctly.
# Only the HTML/JSON response bodies are rewritten for the browser.
#
# IMPORTANT: proxy_set_header must be in EVERY location block because
# nginx does not inherit server-level proxy_set_header when a location
# block defines its own. Each location needs Host + Accept-Encoding.
#
# NOTE: The heredoc is UNQUOTED so $VM_IP expands at script time,
# but nginx variables ($host, $http_upgrade) are escaped with \.
cat > /tmp/fxa-proxy.conf <<NGINXCONF
worker_processes 1;
pid /tmp/nginx.pid;
error_log /tmp/nginx-error.log;

events {
    worker_connections 256;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log /tmp/nginx-access.log;

    # Temp paths writable without root
    client_body_temp_path /tmp/nginx-client-body;
    proxy_temp_path /tmp/nginx-proxy;
    fastcgi_temp_path /tmp/nginx-fastcgi;
    uwsgi_temp_path /tmp/nginx-uwsgi;
    scgi_temp_path /tmp/nginx-scgi;

    # Only send "upgrade" Connection header for WebSocket requests
    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        ''      '';
    }

    server {
        listen 3030;
        server_name _;

        # Strip HSTS — content server sends strict-transport-security over
        # plain HTTP, which causes browsers to upgrade requests to HTTPS.
        proxy_hide_header strict-transport-security;

        # Rewrite VM IP URLs to match the actual request host.
        # From host (VM_IP): no-op (VM_IP -> VM_IP).
        # From VM (localhost): rewrites VM_IP -> localhost.
        # Both literal and URL-encoded forms needed (meta tag is URL-encoded).
        sub_filter 'http://${VM_IP}:' 'http://\$host:';
        sub_filter 'http%3A%2F%2F${VM_IP}%3A' 'http%3A%2F%2F\$host%3A';
        sub_filter_once off;
        sub_filter_types text/html application/json text/javascript application/javascript;

        # Settings static assets -> settings dev server (:3000)
        location /static/ {
            proxy_pass http://127.0.0.1:3000;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header Accept-Encoding "";
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
        }
        # No rewrite: the settings dev server serves under /settings/static/ and answers /static/... with its index page.
        location /settings/static/ {
            proxy_pass http://127.0.0.1:3000;
            proxy_set_header Host \$http_host;
            proxy_set_header Accept-Encoding "";
        }
        location ~ ^/(sockjs-node|ws|locales/|legal-docs/|assets/|lang-fix\\.js|query-fix\\.js|favicon\\.(ico|png)|manifest\\.json) {
            proxy_pass http://127.0.0.1:3000;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header Accept-Encoding "";
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
        }

        # Inbox viewer — self-contained HTML page for reading captured emails
        location = /__inbox {
            alias /tmp/inbox-viewer.html;
            default_type text/html;
        }

        # Mail API proxy — avoids CORS when inbox viewer fetches from mail_helper
        location /__mail/ {
            rewrite ^/__mail/(.*)$ /mail/\$1 break;
            proxy_pass http://127.0.0.1:9001;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header Accept-Encoding "";
            proxy_read_timeout 5s;
        }

        # Everything else -> content server (:3031)
        location / {
            proxy_pass http://127.0.0.1:3031;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header Accept-Encoding "";
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
        }
    }

    # 123done reverse proxy — rewrite hardcoded localhost URLs in client JS
    server {
        listen 8080;
        server_name _;

        sub_filter 'http://localhost:3030' 'http://\$host:3030';
        sub_filter 'http://localhost:3031' 'http://\$host:3031';
        sub_filter 'http://localhost:8080' 'http://\$host:8080';
        sub_filter 'http://127.0.0.1:8080' 'http://\$host:8080';
        sub_filter_once off;
        sub_filter_types text/html application/json text/javascript application/javascript;

        location / {
            proxy_pass http://127.0.0.1:8081;
            proxy_http_version 1.1;
            proxy_set_header Host \$http_host;
            proxy_set_header Accept-Encoding "";
        }
    }
}
NGINXCONF

# ── Step 3b: Ensure goaws (SNS/SQS emulator) is running ──
# The auth server publishes to SNS on account events. If the Go-built goaws
# binary is missing (common on ARM64), start a minimal Node.js stub.
# goaws answers GET / with 400, so `curl -sf` reads a healthy goaws as down
# and the stub then crash-loops on EADDRINUSE. Test the listener instead.
if ! (exec 3<>/dev/tcp/127.0.0.1/4100) 2>/dev/null; then
  log "nothing listening on :4100, starting Node.js SNS stub..."
  cat > /tmp/goaws-stub.js <<'GOAWSSTUB'
const http = require("http");
const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const action = body.match(/Action=(\w+)/)?.[1] || "Unknown";
    if (action === "Publish") {
      res.writeHead(200, { "Content-Type": "text/xml" });
      res.end('<PublishResponse xmlns="http://sns.amazonaws.com/doc/2010-03-31/"><PublishResult><MessageId>stub-' + Date.now() + '</MessageId></PublishResult></PublishResponse>');
    } else if (action === "CreateTopic") {
      res.writeHead(200, { "Content-Type": "text/xml" });
      res.end('<CreateTopicResponse xmlns="http://sns.amazonaws.com/doc/2010-03-31/"><CreateTopicResult><TopicArn>arn:aws:sns:us-east-1:000000000000:stub-topic</TopicArn></CreateTopicResult></CreateTopicResponse>');
    } else if (action === "Subscribe") {
      res.writeHead(200, { "Content-Type": "text/xml" });
      res.end('<SubscribeResponse xmlns="http://sns.amazonaws.com/doc/2010-03-31/"><SubscribeResult><SubscriptionArn>arn:aws:sns:us-east-1:000000000000:stub-topic:stub-sub</SubscriptionArn></SubscribeResult></SubscribeResponse>');
    } else {
      res.writeHead(200, { "Content-Type": "text/xml" });
      res.end('<Response><RequestId>stub</RequestId></Response>');
    }
  });
});
server.listen(4100, "127.0.0.1", () => console.log("[goaws-stub] SNS stub on :4100"));
GOAWSSTUB
  pm2 start /tmp/goaws-stub.js --name goaws-stub 2>&1 | tail -3
fi

# ── Step 3c: Ensure Cloud Tasks emulator is running ──
# The auth server's dev.json sets useLocalEmulator=true: without an emulator on localhost:8123, accountDestroy returns 500 after it deletes the account.
#
# IMPORTANT: The emulator must be running BEFORE the auth server starts,
# because the gRPC client may not reconnect if the initial connection fails.
# We check via PM2 process list (not HTTP, since this is a gRPC server).
if command -v cloud-tasks-emulator >/dev/null 2>&1; then
  if ! pm2 describe cloud-tasks-emulator >/dev/null 2>&1; then
    log "Starting Cloud Tasks emulator on :8123..."
    pm2 start cloud-tasks-emulator --name cloud-tasks-emulator -- \
      -host "0.0.0.0" -port "8123" \
      -queue "projects/test/locations/test/queues/delete-accounts-queue" \
      -queue "projects/test/locations/test/queues/inactive-first-email" \
      -queue "projects/test/locations/test/queues/inactive-second-email" \
      -queue "projects/test/locations/test/queues/inactive-third-email" \
      2>&1 | tail -3
    for i in $(seq 20); do (exec 3<>/dev/tcp/127.0.0.1/8123) 2>/dev/null && break; sleep 0.2; done # its gRPC port
  else
    log "Cloud Tasks emulator already running."
  fi
else
  log "WARN: cloud-tasks-emulator not installed; accountDestroy may return 500"
fi

# ── Step 4: Start FxA application services via PM2 ──
log "Starting FxA services..."

# Auth server (port 9000) — core authentication API
# We use a custom PM2 config to set PUBLIC_URL and OAUTH_URL to localhost:
# the auth server derives its JWT issuer domain from PUBLIC_URL. The oauth
# assertion verification expects "localhost:9000" (from dev.json), so we
# must match that. Services bind to 0.0.0.0 so they're still reachable
# from the host Mac via the VM IP.
cat > /tmp/auth-pm2.config.js <<'AUTHPM2'
const base = require("/workspace/packages/fxa-auth-server/pm2.config.js");
const apps = (base.apps || [base]).map(app => ({
  ...app,
  env: {
    ...app.env,
    PUBLIC_URL: "http://localhost:9000",
    OAUTH_URL: "http://localhost:9000",
    CONTENT_SERVER_URL: "http://localhost:3030",
    CUSTOMS_SERVER_URL: "none",
    PROFILE_SERVER_URL: "http://localhost:1111",
    // Disable Stripe/subscriptions — the sandbox has no Stripe/Play/AppStore
    // backends. When stripeApiKey is set (even to "NOT SET" from dev.json),
    // the JWT access token path calls capabilityService.subscriptionCapabilities()
    // which times out trying to reach those APIs.
    // Setting SUBHUB_STRIPE_APIKEY="" causes CapabilityService to use a mock
    // StripeHelper that returns empty results instantly. PlayBilling and
    // AppleIAP also gracefully return [] when not configured.
    SUBHUB_STRIPE_APIKEY: "",
    SUBSCRIPTIONS_ENABLED: "false",
    // The empty key does not cover it: subscriptionCapabilities always asks the
    // CapabilityManager, which exists only with CMS (Strapi) configured. Without it
    // /v1/oauth/token answers 500 for Sync, Firefox gets no keys, and pairing fails.
    JWT_ACCESS_TOKENS_ENABLED: "false",
    // No Strapi here. With CMS on, /cms/config waits on localhost:1337 until
    // the client gives up (a 499), and the CMS functional specs abort
    // instead of skipping. Off, the route answers at once and they skip.
    CMS_ENABLED: "false",
    MAILER_HOST: "0.0.0.0",
  },
}));
module.exports = { apps };
AUTHPM2
pm2 start /tmp/auth-pm2.config.js 2>&1 | tail -3

# Content server (port 3031, internal) — behind the nginx reverse proxy
# We use a custom PM2 config to override PORT from 3030 to 3031.
#
# URL overrides: The content server embeds these into HTML <meta name="fxa-config">
# tags which the BROWSER reads. We use $VM_IP so the server-side logic
# (sessions, cookies, redirects) works correctly. The nginx sub_filter
# rewrites VM_IP → $host in response bodies so in-VM browsers see
# localhost URLs that match their origin. The heredoc is unquoted so
# $VM_IP expands.
cat > /tmp/content-pm2.config.js <<CONTENTPM2
module.exports = {
  apps: [{
    name: "content",
    script: "node server/bin/fxa-content-server.js",
    cwd: "/workspace/packages/fxa-content-server",
    watch: ["server/**/*.js", "server/**/*.html", "server/**/*.json"],
    env: {
      PORT: "3031",
      PUBLIC_URL: "http://$VM_IP:3030",
      FXA_URL: "http://$VM_IP:9000",
      FXA_OAUTH_URL: "http://$VM_IP:9000",
      FXA_PROFILE_URL: "http://$VM_IP:1111",
      FXA_PROFILE_IMAGES_URL: "http://$VM_IP:1112",
      PROXY_SETTINGS: "true",
      NODE_ENV: "development",
      NODE_OPTIONS: "--openssl-legacy-provider --dns-result-order=ipv4first",
      CONFIG_FILES: "server/config/local.json",
    },
  }],
};
CONTENTPM2
pm2 start /tmp/content-pm2.config.js 2>&1 | tail -3

# Reverse proxy (port 3030) — nginx routes static assets to settings,
# rewrites localhost URLs to match browser origin via sub_filter.
# A second start finds it running: a plain start would fail on the port and end this script here.
if [ -f /tmp/nginx.pid ] && kill -0 "$(cat /tmp/nginx.pid)" 2>/dev/null; then nginx -c /tmp/fxa-proxy.conf -s reload; else nginx -c /tmp/fxa-proxy.conf; fi
log "nginx reverse proxy started on :3030"


# Profile server (port 1111) — user profile API
# Inter-service URLs use localhost (same VM). IMG_URL uses $VM_IP since
# it appears in API responses consumed by the browser.
cat > /tmp/profile-pm2.config.js <<PROFILEPM2
const base = require("/workspace/packages/fxa-profile-server/pm2.config.js");
const apps = (base.apps || [base]).map(app => ({
  ...app,
  env: {
    ...app.env,
    AUTH_SERVER_URL: "http://localhost:9000/v1",
    OAUTH_SERVER_URL: "http://localhost:9000/v1",
    WORKER_URL: "http://localhost:1113",
    IMG_URL: "http://$VM_IP:1112/a/{id}",
  },
}));
module.exports = { apps };
PROFILEPM2
pm2 start /tmp/profile-pm2.config.js 2>&1 | tail -3

# No customs server: the auth server has CUSTOMS_SERVER_URL="none" and does not call it.

# Test RP (port 8080 via nginx, 8081 direct) — relying party for testing OAuth
# 123done's client-side JS hardcodes localhost URLs in a switch(window.location.host)
# default case. We run 123done on :8081 and proxy through nginx on :8080 with
# sub_filter to rewrite localhost → $host, matching the content-server pattern.
cat > /tmp/123done-pm2.config.js <<RPDONEPM2
module.exports = {
  apps: [{
    name: '123done',
    cwd: 'packages/123done',
    script: 'server.js',
    env: {
      PORT: 8081,
      // localhost, not the VM IP: the 123Done client registered in the auth database allows only http://localhost:8080/api/oauth, so /authorization refuses a redirect on the VM IP.
      ISSUER_URI: 'http://localhost:3030',
      REDIRECT_URI: 'http://localhost:8080/api/oauth',
      PKCE_REDIRECT_URI: 'http://localhost:8080/?oauth_pkce_redirect=1',
    },
  }],
};
RPDONEPM2
pm2 start /tmp/123done-pm2.config.js 2>&1 | tail -3

# ── Step 5: Wait and report ──
log "Waiting for services to start..."
# The settings group's tsc watch rewrites fxa-shared's dist while auth still requires it, so auth can die at boot with "Cannot find module './errors'".
# So the waits below restart an errored app once, and fxa-start never returns with a dead auth server.
restarted=" "
restart_errored() {
  local app
  for app in auth content profile; do
    case "$restarted" in *" $app "*) continue ;; esac
    if pm2 jlist 2>/dev/null | sed -n '/^\[/,$p' | jq -e --arg a "$app" '.[] | select(.name==$a and .pm2_env.status=="errored")' >/dev/null 2>&1; then
      log "$app errored at boot; restarting it once..."; restarted="$restarted$app "
      pm2 restart "$app" >/dev/null 2>&1 || true
    fi
  done
}
for i in $(seq 1 120); do
  curl -sf -m 3 http://localhost:9000/__heartbeat__ >/dev/null && break
  [ $(( i % 8 )) -ne 0 ] || restart_errored
  sleep 1
done
curl -sf -m 3 http://localhost:9000/__heartbeat__ >/dev/null || log "WARN: auth server not answering on :9000; see pm2 logs auth"
# A content crash loop (a missing lib dist) shows only as a 502 on :3030: fail, so the caller sees it now.
start_rc=1
for i in $(seq 1 60); do curl -sf -m 5 http://localhost:3030/ >/dev/null && { start_rc=0; break; }; [ $(( i % 8 )) -ne 0 ] || restart_errored; sleep 1; done
[ "$start_rc" = 0 ] || log "ERROR: content not answering on :3030; see pm2 logs content"
restart_errored # profile, which nothing above waits for
[ "$start_rc" != 0 ] || tree_id > "$STAMP" || rm -f "$STAMP"
wait "$admin_pid" || log "WARN: admin server did not start; see /tmp/admin-build.log and /tmp/admin-start.log"

echo ""
pm2 list
echo ""
log "FxA services started."
echo ""
echo "  In-VM URLs (for Playwright tests):"
echo "    Content Server:  http://localhost:3030"
echo "    Auth Server:     http://localhost:9000"
echo "    Settings:        http://localhost:3000"
echo "    Profile:         http://localhost:1111"
echo "    123done (RP):    http://localhost:8080"
echo ""
echo "  Host Mac URLs (external access):"
echo "    Content Server:  http://${VM_IP}:3030"
echo "    Auth Server:     http://${VM_IP}:9000"
echo "    Profile:         http://${VM_IP}:1111"
echo "    123done (RP):    http://${VM_IP}:8080"
echo ""
echo "  Monitor logs:  pm2 logs --lines 20"
echo "  Status:        fxa-start --status"
echo "  Stop:          fxa-start --stop"
exit "$start_rc"

FXASTART
chmod +x /usr/local/bin/fxa-start

echo "==> FxA service launcher installed (/usr/local/bin/fxa-start)."
