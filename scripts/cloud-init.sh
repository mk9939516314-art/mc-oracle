#!/bin/bash
export DEBIAN_FRONTEND=noninteractive
MC_VERSION="1.21.4"
CONTROL_URL="__CONTROL_URL__"
apt-get update -y
apt-get install -y openjdk-21-jre-headless curl jq python3 iptables-persistent openssl
id mc >/dev/null 2>&1 || useradd -m -s /bin/bash mc
mkdir -p /home/mc/server/plugins /home/mc/backups /opt/mc-control /var/lib/mc-control
cd /home/mc/server
URL=$(curl -s "https://fill.papermc.io/v3/projects/paper/versions/${MC_VERSION}/builds/latest" | jq -r '.downloads["server:default"].url')
curl -L -o server.jar "$URL"
echo "eula=true" > eula.txt
RCONPW=$(openssl rand -hex 12)
cat > server.properties <<EOF
server-port=25565
online-mode=true
max-players=20
motd=Oracle Minecraft Server
enable-rcon=true
rcon.port=25575
rcon.password=${RCONPW}
broadcast-rcon-to-ops=false
view-distance=10
EOF
chown -R mc:mc /home/mc

MEM_MB=$(free -m | awk '/Mem:/{print $2}')
XMX=$((MEM_MB*60/100))
XMS=$((MEM_MB*25/100))
if [ "$MEM_MB" -lt 3000 ]; then
  fallocate -l 3G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  echo "/swapfile none swap sw 0 0" >> /etc/fstab
  sed -i 's/^view-distance=.*/view-distance=6/' /home/mc/server/server.properties
  sed -i 's/^max-players=.*/max-players=6/' /home/mc/server/server.properties
fi
cat > /etc/systemd/system/minecraft.service <<EOF
[Unit]
After=network.target
[Service]
User=mc
WorkingDirectory=/home/mc/server
ExecStart=/usr/bin/java -Xms${XMS}M -Xmx${XMX}M -jar server.jar nogui
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF

echo "$CONTROL_URL" > /opt/mc-control/url
cat > /opt/mc-control/agent.py <<'AGENT_END'
import os, re, json, time, socket, struct, subprocess, urllib.request, shutil
from urllib.parse import urlparse
URL = open("/opt/mc-control/url").read().strip()
SRV = "/home/mc/server"
STATE = "/var/lib/mc-control/applied.json"
ALLOWED = {"cdn.modrinth.com", "hangarcdn.papermc.io", "github.com", "objects.githubusercontent.com",
           "release-assets.githubusercontent.com", "api.papermc.io", "fill-data.papermc.io"}

def props():
    d = {}
    for l in open(SRV + "/server.properties"):
        if "=" in l and not l.startswith("#"):
            k, v = l.rstrip("\n").split("=", 1); d[k] = v
    return d

def rcon(cmd):
    pw = props().get("rcon.password", "")
    s = socket.create_connection(("127.0.0.1", 25575), 5); s.settimeout(10)
    def pkt(i, t, b):
        p = struct.pack("<ii", i, t) + b.encode() + b"\x00\x00"
        return struct.pack("<i", len(p)) + p
    def rd():
        n = struct.unpack("<i", s.recv(4))[0]; d = b""
        while len(d) < n: d += s.recv(n - len(d))
        return d[8:-2].decode(errors="ignore")
    s.sendall(pkt(1, 3, pw)); rd()
    s.sendall(pkt(2, 2, cmd)); out = rd(); s.close(); return out

def set_prop(kv):
    k, _, v = kv.partition("=")
    k, v = k.strip(), v.strip()
    if not re.fullmatch(r"[a-z0-9.\-]+", k): print("bad prop", kv); return
    p = SRV + "/server.properties"
    lines = open(p).read().splitlines()
    for i, l in enumerate(lines):
        if l.startswith(k + "="): lines[i] = k + "=" + v; break
    else: lines.append(k + "=" + v)
    open(p, "w").write("\n".join(lines) + "\n"); shutil.chown(p, "mc", "mc")
    print("prop", k, "set (restart pe apply)")

def plugin(url):
    u = urlparse(url)
    if u.scheme != "https" or u.hostname not in ALLOWED: print("host allowed nahi", url); return
    name = os.path.basename(u.path)
    if not name.endswith(".jar"): name = re.sub(r"\W+", "_", u.path.strip("/"))[-40:] + ".jar"
    dest = SRV + "/plugins/" + name
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "mc-agent"}), timeout=120) as r, open(dest, "wb") as f:
        shutil.copyfileobj(r, f)
    shutil.chown(dest, "mc", "mc"); print("plugin", name, "downloaded (restart pe load)")

applied = set(json.load(open(STATE))) if os.path.exists(STATE) else set()
while True:
    try:
        text = urllib.request.urlopen(urllib.request.Request(URL + "?cb=" + str(int(time.time())), headers={"User-Agent": "mc-agent"}), timeout=20).read().decode("utf-8", "ignore")
        for raw in text.splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or line in applied: continue
            body = re.sub(r"\s+#.*$", "", line)
            key, _, val = body.partition(":")
            key, val = key.strip().lower(), val.strip()
            ok = True
            try:
                if key == "cmd": print(rcon(val.lstrip("/")))
                elif key == "prop": set_prop(val)
                elif key == "plugin": plugin(val)
                elif key == "restart": subprocess.run(["systemctl", "restart", "minecraft"])
                elif key == "start": subprocess.run(["systemctl", "start", "minecraft"])
                elif key == "stop": subprocess.run(["systemctl", "stop", "minecraft"])
                else: print("unknown:", line[:80])
            except Exception as e:
                ok = False; print("fail:", line[:60], e)
            if ok:
                applied.add(line); json.dump(sorted(applied), open(STATE, "w"))
    except Exception as e:
        print("fetch fail:", str(e)[:100])
    time.sleep(30)
AGENT_END

cat > /etc/systemd/system/mc-control.service <<EOF
[Unit]
After=network.target
[Service]
ExecStart=/usr/bin/python3 /opt/mc-control/agent.py
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF

echo '0 4 * * * mc tar czf /home/mc/backups/world-$(date +\%F).tar.gz -C /home/mc/server world world_nether world_the_end 2>/dev/null; ls -t /home/mc/backups/*.tar.gz | tail -n +4 | xargs -r rm' > /etc/cron.d/mcbackup

apt-get install -y zip unzip >/dev/null 2>&1
usermod -p '*' mc
install -d -m 700 -o mc -g mc /home/mc/.ssh
echo "__PANEL_PUBKEY__" > /home/mc/.ssh/authorized_keys
chown mc:mc /home/mc/.ssh/authorized_keys; chmod 600 /home/mc/.ssh/authorized_keys
cat > /etc/sudoers.d/mc <<EOF
mc ALL=(root) NOPASSWD: /usr/bin/systemctl start minecraft, /usr/bin/systemctl stop minecraft, /usr/bin/systemctl restart minecraft, /usr/bin/systemctl kill -s SIGKILL minecraft
EOF
chmod 440 /etc/sudoers.d/mc
cat > /opt/mc-control/rcon.py <<'RCONEOF'
import sys, socket, struct
pw = ""
for l in open("/home/mc/server/server.properties"):
    if l.startswith("rcon.password="): pw = l.strip().split("=", 1)[1]
def pkt(i, t, b):
    p = struct.pack("<ii", i, t) + b.encode() + b"\x00\x00"
    return struct.pack("<i", len(p)) + p
s = socket.create_connection(("127.0.0.1", 25575), 5); s.settimeout(10)
def rd():
    n = struct.unpack("<i", s.recv(4))[0]; d = b""
    while len(d) < n: d += s.recv(n - len(d))
    return d[8:-2].decode(errors="ignore")
s.sendall(pkt(1, 3, pw)); rd()
s.sendall(pkt(2, 2, sys.argv[1])); print(rd())
RCONEOF
echo "*/5 * * * * root curl -s 'https://www.duckdns.org/update?domains=redoxsmp&token=__DUCKDNS_TOKEN__&ip=' >/var/log/duckdns.log 2>&1" > /etc/cron.d/duckdns
curl -s "https://www.duckdns.org/update?domains=redoxsmp&token=__DUCKDNS_TOKEN__&ip=" > /var/log/duckdns.log 2>&1
iptables -I INPUT -p tcp --dport 25565 -j ACCEPT
netfilter-persistent save
systemctl daemon-reload
systemctl enable --now minecraft mc-control
