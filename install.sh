#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")"

DOMAIN=""; USE_DOMAIN=""; COUNTRIES=""; PER_COUNTRY=""; REFRESH_MINUTES=""
ADMIN_PASSWORD=""; CF_ACCOUNT_ID=""; CF_API_TOKEN=""; WEB_PORT=""; BEHIND_PROXY=""; ASSUME_YES=0; PUBLIC_HOST=""; POOL_MODE=""

usage() {
  cat <<'EOF'
家宽云互动式安装

用法：
  ./install.sh
  ./install.sh --domain home.example.com --countries JP,KR,US,TH,VN --yes
  ./install.sh --ip --countries JP,KR,US --yes
  ./install.sh --domain home.example.com --behind-proxy --port 18082 --yes

选项：
  --domain 域名          使用自己的域名（推荐，自动 HTTPS）
  --ip                   没有域名，使用 VPS 公网 IP
  --countries 列表       国家代码，逗号分隔，如 JP,KR,US,TH,VN
  --per-country 数字     每国保留线路数，默认 6
  --refresh 数字         拉新间隔分钟，默认 45
  --behind-proxy         已有 Nginx/Caddy 时使用，只监听本机端口
  --port 数字            IP 模式或反代模式的本机端口
  --pool a|ab            模式：a 只用池 A（志愿者家宽，默认）；ab 池 A+池 B（CF 借出口，有封号风险，见下）
  --cf-account 账号ID    Cloudflare 账号 ID（池 B 前台部署用；给了视为 --pool ab）
  --cf-token Token       Cloudflare API Token（需 Pages 编辑权限，池 B 用；给了视为 --pool ab）
  --yes                  不再逐项确认（仍会生成随机密码并显示）
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) DOMAIN="$2"; USE_DOMAIN=1; shift 2;;
    --ip) USE_DOMAIN=0; shift;;
    --countries) COUNTRIES="$2"; shift 2;;
    --per-country) PER_COUNTRY="$2"; shift 2;;
    --refresh) REFRESH_MINUTES="$2"; shift 2;;
    --behind-proxy) BEHIND_PROXY=1; shift;;
    --port) WEB_PORT="$2"; shift 2;;
    --pool) POOL_MODE="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"; shift 2;;
    --cf-account) CF_ACCOUNT_ID="$2"; shift 2;;
    --cf-token) CF_API_TOKEN="$2"; shift 2;;
    --yes|-y) ASSUME_YES=1; shift;;
    --help|-h) usage; exit 0;;
    *) echo "未知选项：$1" >&2; usage; exit 2;;
  esac
done

case "$POOL_MODE" in ''|a|ab) ;; *) echo "--pool 只能是 a 或 ab" >&2; usage; exit 2;; esac
# 兼容旧用法：给了 CF 参数就等于选了池 A+池 B
if [ -n "$CF_ACCOUNT_ID" ] || [ -n "$CF_API_TOKEN" ]; then POOL_MODE="ab"; fi

say() { printf '\n\033[1;32m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die() { printf '\033[1;31m错误：%s\033[0m\n' "$*" >&2; exit 1; }
ask() {
  local prompt="$1" default="${2:-}" value=""
  if [ "$ASSUME_YES" = 1 ]; then printf '%s' "$default"; return; fi
  if [ -n "$default" ]; then read -r -p "$prompt [$default] 直接回车用默认：" value || true
  else read -r -p "$prompt：" value || true; fi
  printf '%s' "${value:-$default}"
}
ask_yes_no() {
  local prompt="$1" default="${2:-y}" value=""
  if [ "$ASSUME_YES" = 1 ]; then [ "$default" = y ]; return; fi
  read -r -p "$prompt 是输 y，否输 n [$default] 直接回车用默认：" value || true
  value="${value:-$default}"
  case "$value" in y|Y|yes|YES|是) return 0;; *) return 1;; esac
}
port_in_use() {
  ss -tln 2>/dev/null | grep -Eq ":$1[[:space:]]"
}
# 端口先检测：默认被占就给备选列表让用户选序号，不用懂端口
ask_port() {
  local label="$1" default="$2" choice port
  if [ "$ASSUME_YES" = 1 ]; then printf '%s' "$default"; return; fi
  if ! port_in_use "$default"; then
    ask "$label" "$default"; return
  fi
  warn "端口 $default 已被占用，不能用。" >&2
  echo "请选一个空闲端口，输入序号：" >&2
  local options=() i=1
  for port in 8080 8888 18080 18082 28080; do
    [ "$port" = "$default" ] && continue
    if port_in_use "$port"; then
      echo "  $i) $port（已被占用）" >&2
    else
      echo "  $i) $port（空闲，推荐）" >&2
    fi
    options+=("$port"); i=$((i+1))
  done
  echo "  0) 自己输入端口号" >&2
  while true; do
    choice="$(ask '输入序号' '1')"
    case "$choice" in
      0) port="$(ask '输入端口号' '')";;
      [1-5]) port="${options[$((choice-1))]}";;
      *) warn "请输入 0-5 的序号" >&2; continue;;
    esac
    if [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; then
      if port_in_use "$port"; then warn "端口 $port 也被占用，换一个。" >&2; continue; fi
      printf '%s' "$port"; return
    fi
    warn "端口号不正确，请输入 1-65535 的数字。" >&2
  done
}
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null || die "请用 root 运行，或先安装 sudo"
  SUDO="sudo"
fi

install_docker() {
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then return; fi
  say "正在安装 Docker 和 Docker Compose……"
  if command -v apt-get >/dev/null; then
    $SUDO apt-get update
    $SUDO apt-get install -y docker.io docker-compose-v2 curl ca-certificates python3
  elif command -v dnf >/dev/null; then
    $SUDO dnf install -y docker docker-compose-plugin curl ca-certificates python3
  elif command -v yum >/dev/null; then
    $SUDO yum install -y docker docker-compose-plugin curl ca-certificates python3
  else
    die "暂不支持自动安装 Docker 的系统，请先手动安装 Docker Compose"
  fi
  $SUDO systemctl enable --now docker || true
}
install_docker
command -v python3 >/dev/null || die "需要 python3"
command -v curl >/dev/null || die "需要 curl"

PUBLIC_IP="$(curl -fsSL --max-time 10 https://api.ipify.org || curl -fsSL --max-time 10 https://icanhazip.com || true)"
PUBLIC_IP="$(printf '%s' "$PUBLIC_IP" | tr -d '[:space:]')"
[ -n "$PUBLIC_IP" ] || die "无法检测 VPS 公网 IP"

say "家宽云安装向导"
echo "检测到 VPS 公网 IP：$PUBLIC_IP"
if [ -z "$USE_DOMAIN" ]; then
  if ask_yes_no "你有已经解析到这台 VPS 的域名吗" y; then USE_DOMAIN=1; else USE_DOMAIN=0; fi
fi

if [ "$USE_DOMAIN" = 1 ]; then
  [ -n "$DOMAIN" ] || DOMAIN="$(ask '请输入域名，例如 home.example.com' '')"
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]' | sed 's#^https\?://##;s#/.*$##')"
  [[ "$DOMAIN" =~ ^[a-z0-9.-]+\.[a-z]{2,}$ ]] || die "域名格式不正确：$DOMAIN"
  DNS_IPS="$(python3 - "$DOMAIN" <<'PY'
import socket,sys
try:
 print(' '.join(sorted({x[4][0] for x in socket.getaddrinfo(sys.argv[1],None,socket.AF_INET)})))
except Exception:
 print('')
PY
)"
  echo "域名解析：${DNS_IPS:-未解析}"
  if ! printf ' %s ' "$DNS_IPS" | grep -q " $PUBLIC_IP "; then
    warn "域名还没有解析到这台 VPS。请先添加 A 记录：$DOMAIN -> $PUBLIC_IP"
    if [ "$ASSUME_YES" = 1 ]; then
      warn "--yes 模式：继续安装，DNS 生效后网站自动可用。"
    elif ! ask_yes_no "解析还没生效，仍要继续安装吗" n; then
      echo "先去改 DNS，生效后重新运行 ./install.sh"; exit 0
    fi
  fi
  PUBLIC_HOST="$DOMAIN"; PUBLIC_SCHEME="https"; PUBLIC_PORT=443
else
  PUBLIC_HOST="$PUBLIC_IP"; PUBLIC_SCHEME="http"; PUBLIC_PORT="${WEB_PORT:-80}"
fi

if [ -z "$BEHIND_PROXY" ]; then
  if [ "$USE_DOMAIN" = 1 ] && { ss -tln 2>/dev/null | grep -Eq ':(80|443)[[:space:]]'; }; then
    warn "检测到 80/443 已被占用，可能已有网站或节点。"
    if ask_yes_no "改用本机反代模式吗（你现有的 Nginx/Caddy 再转发进来）" y; then BEHIND_PROXY=1; else BEHIND_PROXY=0; fi
  else
    BEHIND_PROXY=0
  fi
fi
if [ "$BEHIND_PROXY" = 1 ]; then
  WEB_PORT="${WEB_PORT:-$(ask_port '本机监听端口' '18082')}"
  PUBLIC_PORT=443; PUBLIC_SCHEME="https"
elif [ "$USE_DOMAIN" = 0 ]; then
  WEB_PORT="${WEB_PORT:-$(ask_port '网站端口' '80')}"
  PUBLIC_PORT="$WEB_PORT"
  if [ "$WEB_PORT" != 80 ]; then
    warn "提醒：网站用 $WEB_PORT 端口。如果打不开，去 VPS 面板防火墙/安全组放行 $WEB_PORT 端口。"
  fi
else
  WEB_PORT=80
fi

[ -n "$COUNTRIES" ] || COUNTRIES="$(ask '要挖哪些国家，代码逗号分隔' 'JP,KR,US,TH,VN')"
COUNTRIES="$(printf '%s' "$COUNTRIES" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]' | sed 's/,,*/,/g;s/^,//;s/,$//')"
[[ "$COUNTRIES" =~ ^[A-Z]{2}(,[A-Z]{2})*$ ]] || die "国家列表格式不正确：$COUNTRIES"
[ -n "$PER_COUNTRY" ] || PER_COUNTRY="$(ask '每个国家保留几条线路' '6')"
[ -n "$REFRESH_MINUTES" ] || REFRESH_MINUTES="$(ask '每隔多少分钟拉新换血' '45')"
[[ "$PER_COUNTRY" =~ ^[1-8]$ ]] || die "每国线路数请输入 1-8"
[[ "$REFRESH_MINUTES" =~ ^[0-9]+$ ]] && [ "$REFRESH_MINUTES" -ge 5 ] || die "拉新间隔至少 5 分钟"

if [ -f data/config.json ] && [ "$ASSUME_YES" != 1 ]; then
  warn "检测到已有安装。继续会保留原 UUID、订阅 token 和管理员密码，只更新域名/国家等设置。"
  ask_yes_no "继续吗" y || exit 0
fi

ask_admin_password() {
  echo
  say "设置管理员密码"
  echo "管理员密码用来登录网站看订阅链接。"
  echo "自己设置一个并记好，直接回车自动生成。"
  while true; do
    read -r -s -p "请设置管理员密码（直接回车则自动生成一个）：" ADMIN_PASSWORD || true; echo
    if [ -z "$ADMIN_PASSWORD" ]; then
      ADMIN_PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(12))')"
      echo "已自动生成管理员密码，安装结束时会显示，请保存好。"
      break
    fi
    if [ "${#ADMIN_PASSWORD}" -lt 6 ]; then
      warn "密码太短，至少 6 位，请重新设置。"; continue
    fi
    read -r -s -p "请再输入一次确认：" ADMIN_PASSWORD2 || true; echo
    if [ "$ADMIN_PASSWORD" = "$ADMIN_PASSWORD2" ]; then break; fi
    warn "两次输入不一致，请重新设置。"
  done
}

if [ ! -f data/config.json ]; then
  if [ "$ASSUME_YES" = 1 ]; then
    ADMIN_PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(12))')"
  else
    ask_admin_password
  fi
elif [ "$ASSUME_YES" != 1 ]; then
  if ask_yes_no "要修改管理员密码吗" n; then ask_admin_password; fi
fi

# ---- 选择模式：只用池 A，还是池 A+池 B ----
if [ -z "$POOL_MODE" ]; then
  if [ "$ASSUME_YES" = 1 ]; then
    POOL_MODE="a"
  else
    # 重跑安装时，默认沿用上次的选择
    EXISTING_POOL="$(python3 -c 'import json;print(json.load(open("data/config.json")).get("pool_mode",""))' 2>/dev/null || true)"
    DEFAULT_CHOICE=1; [ "$EXISTING_POOL" = "ab" ] && DEFAULT_CHOICE=2
    say "选择模式"
    echo "  1) 只用池 A（推荐）"
    echo "     志愿者家庭宽带出口，零风险，不用任何第三方账号"
    echo "  2) 池 A + 池 B"
    echo "     多一条 Cloudflare 借出口节点，有风险，下一步会说明"
    while true; do
      POOL_CHOICE="$(ask '请选择模式，输入 1 或 2' "$DEFAULT_CHOICE")"
      case "$POOL_CHOICE" in
        1) POOL_MODE="a"; break;;
        2) POOL_MODE="ab"; break;;
        *) warn "请输入 1 或 2";;
      esac
    done
  fi
fi

if [ "$POOL_MODE" = "ab" ] && { [ -z "$CF_ACCOUNT_ID" ] || [ -z "$CF_API_TOKEN" ]; }; then
  if [ "$ASSUME_YES" = 1 ]; then
    warn "已选池 A+池 B，但没给 --cf-account/--cf-token：池 B 只挖矿不部署节点，补上参数重跑脚本即可启用。"
  else
    say "Cloudflare 借出口（池 B）——先看风险"
    warn "池 B 的前台会部署到你自己的 Cloudflare 账号上（免费 Pages 项目）。"
    warn "Cloudflare 条款不允许把 Pages/Workers 当代理用：有被自动系统判为网络滥用、项目被删、甚至账号受限的可能。"
    warn "强烈建议用一个单独注册的小号，不要用绑了重要域名的主账号。"
    warn "真被封了也不用慌：换个小号，重新运行 ./install.sh 填新账号即可，池 A 不受影响。"
    echo "低风险策略（脚本自动执行）：前台只部署一次、尽量少改；落地还活着绝不换；"
    echo "重部署最多每 24 小时一次；部署被拒后冷却 7 天不再尝试。宁可节点暂时下线，也不连环触发风控。"
    echo
    echo "需要：Cloudflare 账号 ID（控制台右侧栏可看）和一个带 Pages 编辑权限的 API Token"
    echo "（控制台 My Profile -> API Tokens -> Create Token，权限选 Account -> Cloudflare Pages: Edit）。"
    echo "直接回车跳过 = 只用池 A，以后重跑脚本可再补。"
    # 重跑安装且旧配置里已有 CF 账号时，不用重复填
    if [ -z "$CF_ACCOUNT_ID" ] && python3 -c 'import json,sys;c=json.load(open("data/config.json"));sys.exit(0 if c.get("cf_account_id") and c.get("cf_api_token") else 1)' 2>/dev/null; then
      echo "检测到已有 CF 账号配置，沿用旧账号。"
      CF_ACCOUNT_ID="(沿用已有配置)"; CF_API_TOKEN="(沿用已有配置)"
    fi
    [ -n "$CF_ACCOUNT_ID" ] || CF_ACCOUNT_ID="$(ask 'Cloudflare 账号 ID' '')"
    if [ -n "$CF_ACCOUNT_ID" ] && [ -z "$CF_API_TOKEN" ]; then
      read -r -s -p "Cloudflare API Token：" CF_API_TOKEN || true; echo
    fi
    if [ -z "$CF_ACCOUNT_ID" ] || [ -z "$CF_API_TOKEN" ]; then
      warn "没填全 CF 账号，改为只用池 A。"
      POOL_MODE="a"; CF_ACCOUNT_ID=""; CF_API_TOKEN=""
    fi
  fi
fi

say "安装摘要"
echo "访问地址：$PUBLIC_SCHEME://$PUBLIC_HOST$([ "$PUBLIC_PORT" = 443 ] || [ "$PUBLIC_PORT" = 80 ] && echo '' || echo ":$PUBLIC_PORT")"
echo "国家：$COUNTRIES；每国 $PER_COUNTRY 条；每 $REFRESH_MINUTES 分钟拉新"
echo "模式：$([ "$BEHIND_PROXY" = 1 ] && echo "本机反代 127.0.0.1:$WEB_PORT" || echo '直接对外')"
if [ "$POOL_MODE" = "ab" ]; then echo "池子：池 A + 池 B（CF 借出口，账号 ${CF_ACCOUNT_ID:-未填}）"; else echo "池子：只用池 A（志愿者家宽）"; fi
if [ "$ASSUME_YES" != 1 ]; then ask_yes_no "确认开始安装吗" y || exit 0; fi

mkdir -p data
if [ "$USE_DOMAIN" = 1 ] && [ "$BEHIND_PROXY" != 1 ]; then CADDY_SITE="$DOMAIN"; else CADDY_SITE=":8080"; fi
PUBLIC_HOST="$PUBLIC_HOST" PUBLIC_SCHEME="$PUBLIC_SCHEME" PUBLIC_PORT="$PUBLIC_PORT" \
COUNTRIES="$COUNTRIES" PER_COUNTRY="$PER_COUNTRY" REFRESH_MINUTES="$REFRESH_MINUTES" CADDY_SITE="$CADDY_SITE" \
ADMIN_PASSWORD="$ADMIN_PASSWORD" CF_ACCOUNT_ID="$CF_ACCOUNT_ID" CF_API_TOKEN="$CF_API_TOKEN" POOL_MODE="$POOL_MODE" python3 <<'PY'
import hashlib,json,os,secrets,uuid
path='data/config.json'
try: cfg=json.load(open(path))
except Exception: cfg={}
cfg.update({
 'public_host':os.environ['PUBLIC_HOST'],'public_scheme':os.environ['PUBLIC_SCHEME'],
 'public_port':int(os.environ['PUBLIC_PORT']),'countries':os.environ['COUNTRIES'].split(','),
 'per_country':int(os.environ['PER_COUNTRY']),'refresh_minutes':int(os.environ['REFRESH_MINUTES']),
 'caddy_site':os.environ.get('CADDY_SITE') or ':8080'})
cfg.setdefault('uuid',str(uuid.uuid4()))
cfg.setdefault('sub_token',secrets.token_urlsafe(24))
cfg.setdefault('controller_secret',secrets.token_urlsafe(32))
cfg['pool_mode']=os.environ.get('POOL_MODE') if os.environ.get('POOL_MODE') in ('a','ab') else 'a'
if os.environ.get('CF_ACCOUNT_ID') and not os.environ['CF_ACCOUNT_ID'].startswith('('): cfg['cf_account_id']=os.environ['CF_ACCOUNT_ID']
if os.environ.get('CF_API_TOKEN') and not os.environ['CF_API_TOKEN'].startswith('('): cfg['cf_api_token']=os.environ['CF_API_TOKEN']
password=os.environ.get('ADMIN_PASSWORD') or ''
if password:
    salt=secrets.token_bytes(16); iterations=240000
    digest=hashlib.pbkdf2_hmac('sha256',password.encode(),salt,iterations)
    cfg['admin_password_hash']=f"sha256${iterations}${salt.hex()}${digest.hex()}"
json.dump(cfg,open(path,'w'),ensure_ascii=False,indent=2)
os.chmod(path,0o600)
PY

python3 - "$COUNTRIES" "$USE_DOMAIN" "$BEHIND_PROXY" "$DOMAIN" <<'PY'
import sys
countries=sys.argv[1].split(','); use_domain=sys.argv[2]=='1'; behind=sys.argv[3]=='1'; domain=sys.argv[4]
routes=[]
for i,cc in enumerate(countries):
    routes.append(f"""    @ws_{cc.lower()} path /ws/{cc.lower()} /ws/{cc.lower()}/*
    handle @ws_{cc.lower()} {{
        reverse_proxy core:{21000+i}
    }}""")
    for k in range(2,7):
        routes.append(f"""    @ws_{cc.lower()}{k} path /ws/{cc.lower()}{k} /ws/{cc.lower()}{k}/*
    handle @ws_{cc.lower()}{k} {{
        reverse_proxy core:{24000+i*8+(k-2)}
    }}""")
body='\n'.join(routes)+"""
    handle {
        reverse_proxy app:8080
    }
    encode gzip
    header {
        X-Content-Type-Options nosniff
        Referrer-Policy no-referrer
        -Server
    }
"""
site=domain if (use_domain and not behind) else ":8080"
text="{\n    admin 0.0.0.0:2019\n}\n"+f"{site} {{\n{body}}}\n"
open('data/Caddyfile','w').write(text)
PY

if [ "$BEHIND_PROXY" = 1 ]; then
  WEB_BIND=127.0.0.1; HTTPS_BIND=127.0.0.1; HTTPS_PORT=18443
elif [ "$USE_DOMAIN" = 1 ]; then
  WEB_BIND=0.0.0.0; HTTPS_BIND=0.0.0.0; HTTPS_PORT=443; WEB_PORT=80
else
  WEB_BIND=0.0.0.0; HTTPS_BIND=127.0.0.1; HTTPS_PORT=18443
fi
cat > .env <<EOF
WEB_BIND=$WEB_BIND
WEB_PORT=$WEB_PORT
HTTPS_BIND=$HTTPS_BIND
HTTPS_PORT=$HTTPS_PORT
EOF
chmod 600 .env data/config.json

say "正在启动服务，第一次挖家宽可能需要几分钟……"
$SUDO docker compose up -d --build
for i in $(seq 1 60); do
  if curl -fsS --max-time 3 "http://127.0.0.1:$WEB_PORT/health" >/dev/null 2>&1; then break; fi
  sleep 2
done
$SUDO docker compose ps
BASE="$PUBLIC_SCHEME://$PUBLIC_HOST"
if [ "$PUBLIC_PORT" != 443 ] && [ "$PUBLIC_PORT" != 80 ]; then BASE="$BASE:$PUBLIC_PORT"; fi
TOKEN="$(python3 -c 'import json;print(json.load(open("data/config.json"))["sub_token"])')"
say "安装完成"
echo "网站：$BASE"
echo "小火箭订阅：$BASE/sub/$TOKEN"
echo "Clash Meta 订阅：$BASE/clash/$TOKEN"
[ -n "$ADMIN_PASSWORD" ] && echo "管理员密码：$ADMIN_PASSWORD（请保存好）"
if [ "$BEHIND_PROXY" = 1 ]; then
  echo "反代模式：请把现有 Nginx/Caddy 的 $DOMAIN 转发到 http://127.0.0.1:$WEB_PORT，并保留 WebSocket Upgrade。"
fi
echo "查看日志：docker compose logs -f app core web"
