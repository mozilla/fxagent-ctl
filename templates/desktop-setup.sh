#!/bin/bash
# Runs as root on a session runner: a Linux desktop a person can open through
# noVNC. Safe to run again.
#
# The desktop user cannot read the agent's home (the agent's login lives
# there), sees the repo read-only, and reaches only this VM.
# The agent cannot reach the VNC ports, so it cannot watch or drive the desktop.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# The page Firefox opens ($3), else FxA.
home="${3:-http://localhost:3030/}"
[[ "$home" =~ ^http://localhost:[0-9]+/$ ]] || { echo "ERROR: the desktop page must be http://localhost:<port>/" >&2; exit 1; }

if ! command -v Xtigervnc >/dev/null || ! command -v firefox >/dev/null || ! command -v wmctrl >/dev/null; then
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg -o /etc/apt/keyrings/packages.mozilla.org.asc
  echo "deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main" > /etc/apt/sources.list.d/mozilla.list
  # Ubuntu's firefox is a snap wrapper; Mozilla's own build wins.
  printf 'Package: *\nPin: origin packages.mozilla.org\nPin-Priority: 1000\n' > /etc/apt/preferences.d/mozilla
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends xfce4 xfce4-terminal thunar dbus-x11 \
    tigervnc-standalone-server tigervnc-tools novnc websockify firefox wmctrl xfonts-base fonts-dejavu >/tmp/desktop-apt.log 2>&1
fi

id viewer >/dev/null 2>&1 || useradd -m -s /bin/bash viewer
mkdir -p /srv/workspace
# A team with no FxA tree gets an empty folder: a failed mount would stop the desktop.
if ! mountpoint -q /srv/workspace && [ -d /home/agent/fxa ]; then
  mount --bind /home/agent/fxa /srv/workspace
  mount -o remount,bind,ro /srv/workspace
fi

v="$(id -u viewer)"; a="$(id -u agent)"
# At the top of the chain: the agent's egress rules end with an ACCEPT for
# everyone else, so rules appended after it never match. Drop any older viewer
# rules first, so a rerun also fixes a runner set up in the wrong order.
# No older rules on a fresh runner: grep finds nothing, which is not a failure.
iptables -S OUTPUT | { grep -- "--uid-owner $v " || true; } | sed 's/^-A /-D /' | while read -r r; do eval "iptables $r"; done
iptables -I OUTPUT 1 -m owner --uid-owner "$v" -j REJECT
# The content server links to the VM's own address, not localhost.
for ip in $(hostname -I); do iptables -I OUTPUT 1 -m owner --uid-owner "$v" -d "$ip" -j ACCEPT; done
iptables -I OUTPUT 1 -m owner --uid-owner "$v" -o lo -j ACCEPT
# websockify runs as the viewer: let it answer the gateway's connections.
iptables -I OUTPUT 1 -m owner --uid-owner "$v" -m conntrack --ctstate ESTABLISHED -j ACCEPT
iptables -C OUTPUT -m owner --uid-owner "$a" -o lo -p tcp -m multiport --dports 5901,6080 -j REJECT 2>/dev/null \
  || iptables -I OUTPUT 1 -m owner --uid-owner "$a" -o lo -p tcp -m multiport --dports 5901,6080 -j REJECT

# The desktop is for looking at the FxA stack: start it when it is not running
# (the agent starts it only when a request needs it). It runs as the agent,
# as when the agent starts it.
if [ -d /home/agent/fxa ] && ! ss -ltn | grep -q ':3030 ' && ! pgrep -u agent -f fxa-start >/dev/null; then
  sudo -u agent bash -c 'cd /workspace && nohup setsid bash -c "source /etc/agent-env.sh && fxa-start" > /workspace/.fxa-auto-stack-start.log 2>&1 < /dev/null & disown'
  echo "stack=starting"
fi

# websockify accepts any origin, so a page in the person's browser could reach
# the tunnel; a password per runner stops it.
if [ ! -s /root/.desktop-password ]; then
  (umask 077; openssl rand -base64 12 | tr -dc 'A-Za-z0-9' | cut -c1-8 > /root/.desktop-password)
fi
pw="$(cat /root/.desktop-password)"

# The full-screen page, passed in base64 as $1.
[ -n "${1:-}" ] && printf '%s' "$1" | base64 -d > /usr/share/novnc/fxa.html
# The mail viewer the proxy serves, as $2.
[ -n "${2:-}" ] && printf '%s' "$2" | base64 -d | install -m 644 -o agent -g agent /dev/stdin /tmp/inbox-viewer.html

# Firefox for the desktop: no first-run terms or welcome, the local stack as
# the home page (the Home button), and its other pages on the bookmarks toolbar,
# each opening in a new tab so the page under test stays open.
mkdir -p /usr/lib/firefox/distribution
cat > /usr/lib/firefox/distribution/policies.json <<POLICIES
{"policies": {
  "SkipTermsOfUse": true,
  "OverrideFirstRunPage": "",
  "OverridePostUpdatePage": "",
  "DontCheckDefaultBrowser": true,
  "DisableAppUpdate": true,
  "Homepage": {"URL": "${home}", "StartPage": "homepage"},
  "DisplayBookmarksToolbar": "always",
  "NoDefaultBookmarks": true,
  "Preferences": {"browser.tabs.loadBookmarksInTabs": {"Value": true, "Status": "default"},
    "browser.tabs.closeWindowWithLastTab": {"Value": false, "Status": "default"}},
  "Bookmarks": [
    {"Title": "Settings", "URL": "http://localhost:3030/settings", "Placement": "toolbar"},
    {"Title": "Inbox", "URL": "http://localhost:3030/__inbox", "Placement": "toolbar"},
    {"Title": "123done", "URL": "http://localhost:8080/", "Placement": "toolbar"}
  ]
}}
POLICIES

# FxA's dev profile as plain prefs: the agent can write the repo, so its code runs as the agent, and the viewer
# gets only scalar prefs with these names.
prefs=/home/viewer/fxa-prefs.js; rm -f "$prefs"
if [ -e /home/agent/fxa/packages/fxa-dev-launcher/profile.mjs ]; then
  { printf 'user_pref("browser.shell.checkDefaultBrowser", false);\n'
    { sudo -u agent -H timeout 20 bash -c 'source /etc/agent-env.sh; cd /home/agent/fxa && node --input-type=module -e "
        const { default: p } = await import(\"/home/agent/fxa/packages/fxa-dev-launcher/profile.mjs\");
        console.log(\"\\nFXAPREFS \" + JSON.stringify(p));"' 2>/dev/null </dev/null || true; } \
      | head -c 200000 | sed -n 's/^FXAPREFS //p' | tail -1 \
      | jq -r 'to_entries[] | select(.key | test("^(identity|services\\.sync|webchannel|signon|browser\\.(uitour|newtabpage|tabs|pocket)|app\\.update|xpinstall|devtools\\.chrome|general\\.warnOnAboutConfig|extensions\\.checkCompatibility)[A-Za-z0-9._-]*$"))
          | select(.value | type == "string" or type == "boolean" or type == "number") | "user_pref(\(.key | tojson), \(.value | tojson));"' || true
  } > "$prefs"
  grep -q '"identity.fxaccounts.remote.root"' "$prefs" || { echo "WARN: no FxA dev prefs; Firefox opens without them" >&2; }
  chmod 644 "$prefs"
fi

sudo -u viewer -H bash -s "$pw" "$home" <<'VIEWER'
set -euo pipefail
cd ~
mkdir -p ~/.vnc ~/Desktop
ln -sfn /srv/workspace ~/Desktop/fxa
# Firefox with the FxA dev prefs, so FxA, Sync and OAuth use the local stack. Nothing here runs code from the repo.
# Firefox opens at once on this page, which goes to the stack when it answers.
cat > ~/starting.html <<HTML
<!doctype html><title>Starting</title>
<body style="background:#1c1b22;color:#fbfbfe;font:20px sans-serif;display:grid;place-items:center;height:90vh">
<p>Starting the local stack, about 2 minutes&hellip;</p>
<script>setInterval(()=>fetch('$2',{mode:'no-cors'}).then(()=>location='$2',()=>{}),3000)</script>
HTML
printf '#!/bin/bash\nmkdir -p ~/fxa-profile && cp ~/fxa-prefs.js ~/fxa-profile/user.js\nexec /usr/bin/firefox --no-remote --profile ~/fxa-profile "file://$HOME/starting.html"\n' > ~/fxa-firefox
chmod +x ~/fxa-firefox
mkdir -p ~/.local/share/applications
printf '[Desktop Entry]\nType=Application\nName=Firefox (FxA dev)\nComment=Firefox with the FxA dev profile for the local stack\nExec=%s/fxa-firefox\nIcon=firefox\nTerminal=false\n' "$HOME" \
  | tee ~/.local/share/applications/fxa-firefox.desktop > ~/Desktop/fxa-firefox.desktop
chmod +x ~/Desktop/fxa-firefox.desktop
# A plain background the color of the page around it.
x=~/.config/xfce4/xfconf/xfce-perchannel-xml; mkdir -p "$x"
[ -f "$x/xfce4-desktop.xml" ] || cat > "$x/xfce4-desktop.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-desktop" version="1.0">
  <property name="backdrop" type="empty"><property name="screen0" type="empty">
    <property name="monitorVNC-0" type="empty"><property name="workspace0" type="empty">
      <property name="color-style" type="int" value="0"/>
      <property name="image-style" type="int" value="0"/>
      <property name="rgba1" type="array">
        <value type="double" value="0.11"/><value type="double" value="0.106"/><value type="double" value="0.133"/><value type="double" value="1"/>
      </property>
    </property></property>
  </property></property>
</channel>
XML
# No bottom dock: its launcher starts a Firefox without the FxA dev profile.
[ -f "$x/xfce4-panel.xml" ] || sed '0,/<value type="int" value="2"\/>/{//d}' /etc/xdg/xfce4/panel/default.xml > "$x/xfce4-panel.xml"
(umask 077; printf '%s\n' "$1" | tigervncpasswd -f > ~/.vnc/passwd)
printf '#!/bin/sh\nunset SESSION_MANAGER DBUS_SESSION_BUS_ADDRESS\nexec dbus-launch --exit-with-session startxfce4\n' > ~/.vnc/xstartup
chmod +x ~/.vnc/xstartup
if ! pgrep -u viewer -x Xtigervnc >/dev/null; then
  # SendPrimary=0: only a real copy (Ctrl+C) leaves the desktop, not every selection.
  tigervncserver :1 -localhost yes -SecurityTypes VncAuth -PasswordFile ~/.vnc/passwd \
    -geometry 1440x900 -xstartup ~/.vnc/xstartup -SendPrimary=0 >/tmp/viewer-vnc.log 2>&1
  DISPLAY=:1 xset s off -dpms 2>/dev/null || true  # no screen blanking
fi
# All addresses: the gateway reaches it on the private IP. The GCP firewall
# admits only the gateway's subnet, and the agent is blocked above.
DISPLAY=:1 vncconfig -display :1 -set SendPrimary=0 2>/dev/null || true  # a desktop started before that option
if ! pgrep -u viewer -f 'websockify .*:6080 127.0.0.1:5901' >/dev/null; then
  nohup setsid websockify --web /usr/share/novnc 0.0.0.0:6080 127.0.0.1:5901 >/tmp/viewer-websockify.log 2>&1 </dev/null &
fi
# Mozilla's build runs as firefox-bin; fxa-firefox runs before it.
if ! pgrep -u viewer -f 'fxa-firefox|firefox-bin' >/dev/null; then
  # No FxA tree, no dev profile: plain Firefox on the team's page.
  ff=~/fxa-firefox; [ -s ~/fxa-prefs.js ] || ff="/usr/bin/firefox $2"
  DISPLAY=:1 nohup setsid $ff >/tmp/viewer-firefox.log 2>&1 </dev/null &
fi
# Maximized, Firefox follows the desktop's size, which the page sets from the screen it is
# on (a phone gets a narrow, tall desktop). Unmaximized it keeps 1280 px and runs off a phone.
DISPLAY=:1 nohup setsid bash -c 'for i in $(seq 1 120); do
  id=$(wmctrl -lx | awk "\$3 ~ /Navigator.firefox/ {print \$1; exit}")
  [ -n "$id" ] && { wmctrl -i -r "$id" -b add,maximized_vert,maximized_horz; exit 0; }; sleep 2; done' >/dev/null 2>&1 </dev/null &
VIEWER

# Fail closed: the agent could bind a port first and stand in for the desktop, so every listener must be the viewer's.
for port in 6080 5901; do
  owners=""
  for _ in $(seq 1 20); do
    owners="$(ss -Hltnp "sport = :${port}" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u | while read -r p; do stat -c %U "/proc/$p" 2>/dev/null || true; done | sort -u | paste -sd, -)" || true # no listener yet
    [ -n "$owners" ] && break; sleep 0.5
  done
  if [ "$owners" != viewer ]; then
    pkill -u viewer || true
    echo "ERROR: port ${port} belongs to '${owners:-nobody}', not the desktop user; desktop stopped" >&2
    exit 1
  fi
done

# Fail closed: a desktop whose user reaches the internet is not served.
if sudo -u viewer timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null \
   || sudo -u viewer timeout 5 bash -c 'exec 3<>/dev/tcp/169.254.169.254/80' 2>/dev/null; then
  pkill -u viewer || true
  echo "ERROR: the desktop user reached the internet or the metadata server; desktop stopped" >&2
  exit 1
fi

printf 'ip=%s\n' "$(hostname -I | awk '{print $1}')"
printf 'password=%s\n' "$pw"
