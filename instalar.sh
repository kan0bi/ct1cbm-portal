#!/usr/bin/env bash
set -euo pipefail

# ALTERE PARA O SEU UTILIZADOR E NOME DO REPOSITÓRIO NO GITHUB
GITHUB_USER="SEU_UTILIZADOR"
GITHUB_REPO="ct1cbm-portal"
GITHUB_BRANCH="main"

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${CYAN}"
echo "===================================================="
echo "   Instalador LXC — Portal CT1CBM (Dark Edition)"
echo "===================================================="
echo -e "${NC}"

if ! command -v pct >/dev/null 2>&1; then
  echo -e "${RED}[ERRO] Este script tem de ser executado no Shell do Proxmox VE.${NC}"
  exit 1
fi

if [[ "$GITHUB_USER" == "SEU_UTILIZADOR" ]]; then
  read -r -p "Utilizador do GitHub (ex: joaosilva): " INPUT_USER
  if [[ -z "$INPUT_USER" ]]; then
    echo -e "${RED}[ERRO] Utilizador do GitHub obrigatório.${NC}"
    exit 1
  fi
  GITHUB_USER="$INPUT_USER"
fi

RAW_BASE="https://raw.githubusercontent.com/${GITHUB_USER}/${GITHUB_REPO}/${GITHUB_BRANCH}"

DEFAULT_CTID=$(pvesh get /cluster/nextid 2>/dev/null || echo 150)
DEFAULT_STORAGE=$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $3=="active" {print $1; exit}')
DEFAULT_STORAGE=${DEFAULT_STORAGE:-local-lvm}

read -r -p "ID da LXC [${DEFAULT_CTID}]: " CTID
CTID=${CTID:-$DEFAULT_CTID}

read -r -p "Hostname [ct1cbm-portal]: " HOSTNAME
HOSTNAME=${HOSTNAME:-ct1cbm-portal}

read -r -p "Storage para o disco [${DEFAULT_STORAGE}]: " STORAGE
STORAGE=${STORAGE:-$DEFAULT_STORAGE}

read -r -p "Bridge de rede [vmbr0]: " BRIDGE
BRIDGE=${BRIDGE:-vmbr0}

read -r -p "IP da LXC ('dhcp' ou IP fixo ex: 192.168.1.50/24) [dhcp]: " IP_INPUT
IP_INPUT=${IP_INPUT:-dhcp}

if [[ "$IP_INPUT" == "dhcp" ]]; then
  NET_CFG="name=eth0,bridge=${BRIDGE},ip=dhcp"
else
  [[ "$IP_INPUT" != */* ]] && IP_INPUT="${IP_INPUT}/24"
  GUESS_GW=$(echo "$IP_INPUT" | sed -E 's|^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+/.*|\1.1|')
  read -r -p "Gateway [${GUESS_GW}]: " GW
  GW=${GW:-$GUESS_GW}
  NET_CFG="name=eth0,bridge=${BRIDGE},ip=${IP_INPUT},gw=${GW}"
fi

echo -e "\n${YELLOW}[1/5] A verificar template Debian 12...${NC}"
pveam update >/dev/null
TEMPLATE=$(pveam available -section system | awk '/debian-12-standard/{print $2}' | sort -V | tail -n1)
if [[ -z "$TEMPLATE" ]]; then
  echo -e "${RED}[ERRO] Template debian-12-standard não encontrado.${NC}"
  exit 1
fi

if ! pveam list local | grep -q "$TEMPLATE"; then
  echo -e "${YELLOW}A descarregar ${TEMPLATE}...${NC}"
  pveam download local "$TEMPLATE"
fi

echo -e "${YELLOW}[2/5] A criar e iniciar LXC ${CTID} (${HOSTNAME})...${NC}"
pct create "$CTID" "local:vztmpl/${TEMPLATE}" \
  --hostname "$HOSTNAME" \
  --cores 1 \
  --memory 512 \
  --swap 256 \
  --rootfs "${STORAGE}:2" \
  --net0 "$NET_CFG" \
  --nameserver 1.1.1.1 \
  --features nesting=1 \
  --unprivileged 1 \
  --onboot 1 \
  --start 1

echo -e "${YELLOW}[3/5] A aguardar rede dentro da LXC...${NC}"
for i in $(seq 1 20); do
  if pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

echo -e "${YELLOW}[4/5] A configurar Nginx, Python3 e serviço proxy...${NC}"
cat <<'SETUP_EOF' > /tmp/ct1cbm-setup.sh
#!/usr/bin/env bash
set -e
RAW_BASE="$1"

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y nginx python3 curl
mkdir -p /opt/ct1cbm /var/www/ct1cbm

curl -fsSL "${RAW_BASE}/index.html" -o /var/www/ct1cbm/index.html

cat <<'EOF' > /opt/ct1cbm/proxy.py
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import urllib.request
import urllib.parse
import ssl

class ProxyHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/proxy-clientraw'):
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            target = qs.get('url', ['https://ct1cbm.net/wdl/clientraw.txt'])[0].strip()
            if not target.startswith(('http://', 'https://')):
                target = 'https://' + target
            try:
                ctx = ssl._create_unverified_context()
                req = urllib.request.Request(target, headers={
                    'User-Agent': 'Mozilla/5.0',
                    'Accept': 'text/plain, */*',
                    'Cache-Control': 'no-cache'
                })
                with urllib.request.urlopen(req, context=ctx, timeout=12) as r:
                    data = r.read()
                self.send_response(200)
                self.send_header('Content-Type', 'text/plain; charset=utf-8')
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                self.wfile.write(data)
            except Exception as e:
                self.send_response(502)
                self.send_header('Content-Type', 'text/plain; charset=utf-8')
                self.end_headers()
                self.wfile.write(str(e).encode('utf-8'))
        else:
            self.send_response(404)
            self.end_headers()

if __name__ == '__main__':
    ThreadingHTTPServer(('127.0.0.1', 8080), ProxyHandler).serve_forever()
EOF

cat <<'EOF' > /etc/systemd/system/ct1cbm-proxy.service
[Unit]
Description=Proxy Clientraw CT1CBM
After=network.target

[Service]
ExecStart=/usr/bin/python3 /opt/ct1cbm/proxy.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat <<'EOF' > /etc/nginx/sites-available/ct1cbm
server {
    listen 80 default_server;
    server_name _;

    root /var/www/ct1cbm;
    index index.html;

    location / {
        try_files $uri $uri/ =404;
    }

    location /proxy-clientraw {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        add_header Cache-Control "no-store";
    }
}
EOF

ln -sf /etc/nginx/sites-available/ct1cbm /etc/nginx/sites-enabled/ct1cbm
rm -f /etc/nginx/sites-enabled/default
systemctl daemon-reload
systemctl enable --now ct1cbm-proxy
nginx -t
systemctl restart nginx
SETUP_EOF

pct push "$CTID" /tmp/ct1cbm-setup.sh /tmp/setup.sh
rm -f /tmp/ct1cbm-setup.sh
pct exec "$CTID" -- bash /tmp/setup.sh "$RAW_BASE"
pct exec "$CTID" -- rm -f /tmp/setup.sh

echo -e "${YELLOW}[5/5] A concluir instalação...${NC}"
LXC_IP=$(pct exec "$CTID" -- hostname -I | awk '{print $1}')

echo -e "${GREEN}"
echo "===================================================="
echo "   Instalação concluída com sucesso!"
echo "   LXC ID : ${CTID} (${HOSTNAME})"
echo "   Acesso : http://${LXC_IP}"
echo "===================================================="
echo -e "${NC}"
