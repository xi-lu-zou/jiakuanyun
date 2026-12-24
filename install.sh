#!/usr/bin/env bash
# 家宽云互动式安装（小白友好：每步直接回车用默认，输错会重问不会退出）
set -Eeuo pipefail
cd "$(dirname "$0")"

DOMAIN=""; USE_DOMAIN=""; COUNTRIES=""; PER_COUNTRY=""; REFRESH_MINUTES=""
ADMIN_PASSWORD=""; ADMIN_PASSWORD_GENERATED=0
CF_ACCOUNT_ID=""; CF_API_TOKEN=""; WEB_PORT=""; BEHIND_PROXY=""
ASSUME_YES=0; PUBLIC_HOST=""; POOL_MODE=""
# 显式传了哪些参数（重跑/--yes 时只覆盖显式参数，其余沿用旧设置）
CLI_DOMAIN=0; CLI_IP=0; CLI_COUNTRIES=0; CLI_PER=0; CLI_REFRESH=0
CLI_PORT=0; CLI_BEHIND=0; CLI_POOL=0; CLI_CF_ACCOUNT=0; CLI_CF_TOKEN=0
CF_KEEP=0; CF_CHANGED=0; CF_CLEAR=0
SUDO=""; DOCKER_CMD="docker"; OWN_PORTS=""

usage() {
  cat <<'EOF'
家宽云互动式安装

用法：
  bash install.sh
  bash install.sh --domain home.example.com --countries JP,KR,US,TH,VN --yes
  bash install.sh --ip --countries JP,KR,US --yes
  bash install.sh --domain home.example.com --behind-proxy --port 18082 --yes

选项：
  --domain 域名          使用自己的域名（推荐，自动 HTTPS）
  --ip                   没有域名，使用 VPS 公网 IP（明文 HTTP，仅临时测试）
  --countries 列表       国家代码，逗号分隔，如 JP,KR,US,TH,VN（最多 15 个）
  --per-country 数字     每国保留线路数，1-6，默认 6
  --refresh 数字         拉新间隔分钟，至少 5，默认 45
  --behind-proxy         已有 Nginx/Caddy 时使用，只监听本机端口（必须有域名）
  --port 数字            IP 模式或反代模式的本机端口（域名直连模式不能传）
  --pool a|ab            模式：a 只用池 A（志愿者家宽，默认）；ab 池 A+池 B（CF 借出口，有封号风险）
  --cf-account 账号ID    Cloudflare 账号 ID（池 B 用；给了视为 --pool ab）
  --cf-token Token       Cloudflare API Token（需 Pages 编辑权限；给了视为 --pool ab）
  --yes                  不互动，沿用已有配置，只覆盖显式传的参数
                         首次安装必须同时给 --domain 或 --ip
EOF
}

say()  { printf '\n\033[1;32m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m错误：%s\033[0m\n' "$*" >&2; exit 1; }
trim() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

# ---------- 参数解析 ----------
need_value() { # $1=选项名 $2=剩余参数个数 $3=下一个值(可空)
  if [ "$2" -lt 2 ] || [ -z "${3:-}" ]; then
    echo "错误：$1 后面缺少值。" >&2; usage >&2; exit 2
  fi
  case "$1" in
    --cf-token) ;; # token 本身可能以特殊字符开头，只查缺失
    *) case "$3" in --*) echo "错误：$1 后面缺少值（下一个是选项 $3）。" >&2; usage >&2; exit 2;; esac;;
  esac
}
while [ $# -gt 0 ]; do
  case "$1" in
    --domain) need_value "$1" $# "${2:-}"; DOMAIN="$2"; USE_DOMAIN=1; CLI_DOMAIN=1; shift 2;;
    --ip) USE_DOMAIN=0; CLI_IP=1; shift;;
    --countries) need_value "$1" $# "${2:-}"; COUNTRIES="$2"; CLI_COUNTRIES=1; shift 2;;
    --per-country) need_value "$1" $# "${2:-}"; PER_COUNTRY="$2"; CLI_PER=1; shift 2;;
    --refresh) need_value "$1" $# "${2:-}"; REFRESH_MINUTES="$2"; CLI_REFRESH=1; shift 2;;
    --behind-proxy) BEHIND_PROXY=1; CLI_BEHIND=1; shift;;
    --port) need_value "$1" $# "${2:-}"; WEB_PORT="$2"; CLI_PORT=1; shift 2;;
    --pool) need_value "$1" $# "${2:-}"; POOL_MODE="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"; CLI_POOL=1; shift 2;;
    --cf-account) need_value "$1" $# "${2:-}"; CF_ACCOUNT_ID="$2"; CLI_CF_ACCOUNT=1; shift 2;;
    --cf-token) need_value "$1" $# "${2:-}"; CF_API_TOKEN="$2"; CLI_CF_TOKEN=1; shift 2;;
    --yes|-y) ASSUME_YES=1; shift;;
    --help|-h) usage; exit 0;;
    *) echo "未知选项：$1" >&2; usage >&2; exit 2;;
  esac
done
[ "$CLI_DOMAIN" = 1 ] && [ "$CLI_IP" = 1 ] && die "--domain 和 --ip 不能同时传，二选一。"
case "$POOL_MODE" in ''|a|ab) ;; *) echo "错误：--pool 只能是 a 或 ab。" >&2; usage >&2; exit 2;; esac
if [ "$CLI_BEHIND" = 1 ] && [ "$CLI_IP" = 1 ]; then
  die "--behind-proxy 必须配合域名使用，不能和 --ip 一起传。用法：bash install.sh --domain 你的域名 --behind-proxy --port 18082"
fi
# 兼容旧用法：给了 CF 参数就等于选了池 A+池 B
if [ "$CLI_CF_ACCOUNT" = 1 ] || [ "$CLI_CF_TOKEN" = 1 ]; then POOL_MODE="ab"; CLI_POOL=1; fi

# 非互动终端又没传 --yes：不要一路默认装下去
if [ "$ASSUME_YES" != 1 ] && [ ! -t 0 ]; then
  die "当前不是互动终端，无法逐项询问。请在终端里运行 bash install.sh，或加 --yes 并给完整参数（首次安装需 --domain 或 --ip）。"
fi

# ---------- 基础提问（输错重问，EOF 中止） ----------
read_line() { # $1=提示；结果放全局 REPLY_LINE；EOF 且无内容则中止
  REPLY_LINE=""
  if ! IFS= read -r -p "$1" REPLY_LINE; then
    [ -n "$REPLY_LINE" ] || die "输入中断（EOF），安装已取消。重新运行 bash install.sh 即可。"
  fi
  REPLY_LINE="$(trim "$REPLY_LINE")"
}
ask() { # $1=提示 $2=默认值；结果打印到 stdout
  local prompt="$1" default="${2:-}"
  if [ "$ASSUME_YES" = 1 ]; then printf '%s' "$default"; return; fi
  if [ -n "$default" ]; then read_line "$prompt [$default] 直接回车用默认："
  else read_line "$prompt："; fi
  printf '%s' "${REPLY_LINE:-$default}"
}
ask_yes_no() { # $1=提示 $2=默认 y/n
  local prompt="$1" default="${2:-y}" v
  if [ "$ASSUME_YES" = 1 ]; then [ "$default" = y ]; return; fi
  while true; do
    read_line "$prompt 是输 y，否输 n [$default] 直接回车用默认："
    v="$(printf '%s' "${REPLY_LINE:-$default}" | tr '[:upper:]' '[:lower:]')"
    case "$v" in
      y|yes|是) return 0;;
      n|no|否) return 1;;
      *) warn "没看懂，请输入 y（是）或 n（否），直接回车用默认 [$default]。" >&2;;
    esac
  done
}
ask_choice() { # $1=提示 $2=默认序号 $3=最大序号；结果打印到 stdout
  local prompt="$1" default="$2" max="$3" v
  while true; do
    v="$(ask "$prompt" "$default")"
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 0 ] && [ "$v" -le "$max" ]; then
      printf '%s' "$v"; return
    fi
    warn "请输入 0-$max 的序号。" >&2
  done
}

# ---------- 校验函数 ----------
valid_domain() {
  local d="$1"
  [ "${#d}" -ge 4 ] && [ "${#d}" -le 253 ] || return 1
  [[ "$d" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || return 1
  [[ "$d" =~ \.[a-z]{2,}$ ]] || return 1
  return 0
}
normalize_domain() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's#^https\?://##;s#/.*$##;s#:[0-9]*$##;s#\.$##'
}
normalize_countries() { # 成功打印去重后的列表，失败 return 1
  local raw part seen="" out="" count=0
  raw="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr '，；; ' ',,,,')"
  local IFS=','
  for part in $raw; do
    part="$(trim "$part")"
    [ -n "$part" ] || continue
    [[ "$part" =~ ^[A-Z]{2}$ ]] || return 1
    case " $seen " in *" $part "*) continue;; esac
    seen="$seen $part"; count=$((count+1))
    [ "$count" -le 15 ] || return 1
    out="${out:+$out,}$part"
  done
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}
valid_ipv4() {
  local ip="$1" o
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  for o in $ip; do [ "$o" -le 255 ] || return 1; done
  return 0
}
port_reserved() { case "$1" in 2019|9090|18443) return 0;; *) return 1;; esac; }
port_in_use() { ss -tln 2>/dev/null | grep -Eq ":$1[[:space:]]"; }
port_is_own() { case " $OWN_PORTS " in *" $1 "*) return 0;; *) return 1;; esac; }
port_taken_by_other() { port_in_use "$1" && ! port_is_own "$1"; }
valid_port_value() { # 只查格式/范围/保留端口，不查占用
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ] && ! port_reserved "$1"
}
# 端口提问：默认可用就直接问（可改），被占给备选列表选序号。列表走 stderr。
ask_port() { # $1=标签 $2=默认值
  local label="$1" default="$2" v port choice i
  if [ "$ASSUME_YES" = 1 ]; then printf '%s' "$default"; return; fi
  if valid_port_value "$default" && ! port_taken_by_other "$default"; then
    while true; do
      v="$(ask "$label" "$default")"
      if ! valid_port_value "$v"; then
        warn "端口不正确：请输入 1-65535 的数字（2019/9090/18443 是保留端口，不能用）。" >&2; continue
      fi
      if port_taken_by_other "$v"; then
        warn "端口 $v 已被其他程序占用，换一个。" >&2; continue
      fi
      printf '%s' "$v"; return
    done
  fi
  if port_reserved "$default"; then warn "端口 $default 是保留端口，不能用。" >&2
  else warn "端口 $default 已被其他程序占用，不能用。" >&2; fi
  echo "请选一个空闲端口，输入序号：" >&2
  local options=(); i=1
  for port in 8080 8888 18080 18082 28080; do
    [ "$port" = "$default" ] && continue
    if port_taken_by_other "$port"; then echo "  $i) $port（已被占用）" >&2
    else echo "  $i) $port（空闲，推荐）" >&2; fi
    options+=("$port"); i=$((i+1))
  done
  echo "  0) 自己输入端口号" >&2
  while true; do
    choice="$(ask_choice '输入序号' '1' "${#options[@]}")"
    if [ "$choice" = 0 ]; then
      while true; do
        port="$(ask '输入端口号' '')"
        valid_port_value "$port" && break
        warn "端口不正确：请输入 1-65535 的数字（2019/9090/18443 不能用）。" >&2
      done
    else
      port="${options[$((choice-1))]}"
    fi
    if port_taken_by_other "$port"; then
      warn "端口 $port 也被占用，换一个序号。" >&2; continue
    fi
    printf '%s' "$port"; return
  done
}
# 带校验的数字提问：$1提示 $2默认 $3最小 $4最大 $5错误提示
ask_number() {
  local v
  while true; do
    v="$(ask "$1" "$2")"
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge "$3" ] && [ "$v" -le "$4" ]; then
      printf '%s' "$v"; return
    fi
    if [ "$ASSUME_YES" = 1 ]; then die "$5（当前值：$v）"; fi
    warn "$5" >&2
  done
}

# ---------- 权限与基础工具 ----------
if [ "$(id -u)" -ne 0 ]; then
  command -v sudo >/dev/null || die "请用 root 运行，或先安装 sudo 后再运行 bash install.sh。"
  SUDO="sudo"
  echo "提示：当前不是 root，需要时会用 sudo。也可以改用 root 运行，更省事。"
fi
pkg_install() { # $@=包名；失败 return 1
  if command -v apt-get >/dev/null; then
    $SUDO apt-get update && DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y "$@"
  elif command -v dnf >/dev/null; then
    $SUDO dnf install -y "$@"
  elif command -v yum >/dev/null; then
    $SUDO yum install -y "$@"
  else
    return 1
  fi
}
ensure_base_tools() {
  local missing=() pkgs=()
  command -v python3 >/dev/null || { missing+=(python3); pkgs+=(python3); }
  command -v curl >/dev/null || { missing+=(curl); pkgs+=(curl ca-certificates); }
  if ! command -v ss >/dev/null; then
    missing+=(ss)
    if command -v apt-get >/dev/null; then pkgs+=(iproute2); else pkgs+=(iproute); fi
  fi
  [ "${#missing[@]}" -eq 0 ] && return 0
  say "正在安装缺少的基础工具：${missing[*]}"
  if ! pkg_install "${pkgs[@]}"; then
    die "基础工具安装失败（缺：${missing[*]}）。请手动安装后重跑，例如 Ubuntu/Debian：sudo apt-get update && sudo apt-get install -y python3 curl iproute2 ca-certificates"
  fi
  command -v python3 >/dev/null && command -v curl >/dev/null && command -v ss >/dev/null \
    || die "基础工具仍不全（需要 python3、curl、ss）。请手动安装后重跑 bash install.sh。"
}
ensure_base_tools

# 非 root 时先把本项目文件权限拿回来，避免读不到旧配置/写不进去
fix_project_permissions() {
  [ -n "$SUDO" ] || return 0
  local need=0
  [ -d data ] && [ ! -w data ] && need=1
  [ -f data/config.json ] && [ ! -r data/config.json ] && need=1
  [ -f .env ] && [ ! -w .env ] && need=1
  if [ "$need" = 1 ]; then
    warn "检测到本项目文件权限不属于当前用户，正在用 sudo 修复（只动本项目目录）。"
    $SUDO chown -R "$(id -u):$(id -g)" data 2>/dev/null || true
    [ -f .env ] && $SUDO chown "$(id -u):$(id -g)" .env 2>/dev/null || true
  fi
}
fix_project_permissions

# ---------- 读取已有安装（重跑沿用） ----------
EXISTING=0; CONFIG_CORRUPT=0
OLD_HOST=""; OLD_SCHEME=""; OLD_PUBLIC_PORT=""; OLD_COUNTRIES=""; OLD_PER=""
OLD_REFRESH=""; OLD_POOL=""; OLD_CADDY_SITE=""; OLD_CF_ACCOUNT=""; HAS_OLD_CF=0
OLD_WEB_PORT=""; OLD_HTTPS_PORT=""; OLD_USE_DOMAIN=""; OLD_BEHIND=""; OLD_DOMAIN=""
if [ -f data/config.json ]; then
  set +e
  OLD_DUMP="$(python3 - <<'PY'
import json,sys
try:
    c=json.load(open('data/config.json'))
    if not isinstance(c,dict): raise ValueError('not dict')
except Exception:
    sys.exit(3)
def g(k,d=''):
    v=c.get(k,d)
    return '' if v is None else str(v)
print('OLD_HOST='+g('public_host'))
print('OLD_SCHEME='+g('public_scheme'))
print('OLD_PUBLIC_PORT='+g('public_port'))
print('OLD_COUNTRIES='+','.join(str(x) for x in (c.get('countries') or [])))
print('OLD_PER='+g('per_country'))
print('OLD_REFRESH='+g('refresh_minutes'))
print('OLD_POOL='+g('pool_mode'))
print('OLD_CADDY_SITE='+g('caddy_site'))
print('OLD_CF_ACCOUNT='+g('cf_account_id'))
print('HAS_OLD_CF=' + ('1' if c.get('cf_account_id') and c.get('cf_api_token') else '0'))
PY
)"
  OLD_RC=$?
  set -e
  if [ "$OLD_RC" = 3 ]; then
    CONFIG_CORRUPT=1
    BACKUP="data/config.json.bak-$(date +%Y%m%d%H%M%S)"
    cp data/config.json "$BACKUP" 2>/dev/null || $SUDO cp data/config.json "$BACKUP"
    warn "警告：已有配置文件 data/config.json 已损坏，无法读取。"
    warn "已备份到 $BACKUP。继续安装会生成全新配置，订阅链接和管理员密码都会重置，旧订阅将失效。"
    if [ "$ASSUME_YES" != 1 ]; then
      ask_yes_no "确认重置配置继续安装吗" n || { echo "已取消。修好 data/config.json 后再重跑。"; exit 0; }
    fi
  elif [ "$OLD_RC" = 0 ]; then
    EXISTING=1
    while IFS='=' read -r k v; do
      case "$k" in
        OLD_HOST|OLD_SCHEME|OLD_PUBLIC_PORT|OLD_COUNTRIES|OLD_PER|OLD_REFRESH|OLD_POOL|OLD_CADDY_SITE|OLD_CF_ACCOUNT|HAS_OLD_CF)
          printf -v "$k" '%s' "$v";;
      esac
    done <<EOF
$OLD_DUMP
EOF
  fi
fi
if [ -f .env ]; then
  OLD_WEB_PORT="$(sed -n 's/^WEB_PORT=//p' .env | tail -1 | tr -d '[:space:]')"
  OLD_HTTPS_PORT="$(sed -n 's/^HTTPS_PORT=//p' .env | tail -1 | tr -d '[:space:]')"
fi
if [ "$EXISTING" = 1 ]; then
  if [ "$OLD_SCHEME" = https ] && [ -n "$OLD_HOST" ] && ! valid_ipv4 "$OLD_HOST"; then
    OLD_USE_DOMAIN=1; OLD_DOMAIN="$OLD_HOST"
    if [ "$OLD_CADDY_SITE" = ":8080" ]; then OLD_BEHIND=1; else OLD_BEHIND=0; fi
  elif [ -n "$OLD_HOST" ]; then
    OLD_USE_DOMAIN=0; OLD_BEHIND=0
  fi
  # 旧值做合理性过滤，坏值不拿来当默认
  OLD_COUNTRIES="$(normalize_countries "$OLD_COUNTRIES" 2>/dev/null || true)"
  [[ "$OLD_PER" =~ ^[0-9]+$ ]] || OLD_PER=""
  [ -n "$OLD_PER" ] && [ "$OLD_PER" -gt 6 ] && OLD_PER=6
  [ -n "$OLD_PER" ] && [ "$OLD_PER" -lt 1 ] && OLD_PER=""
  [[ "$OLD_REFRESH" =~ ^[0-9]+$ ]] && [ "$OLD_REFRESH" -ge 5 ] || OLD_REFRESH=""
  case "$OLD_POOL" in a|ab) ;; *) OLD_POOL="";; esac
  valid_port_value "$OLD_WEB_PORT" || OLD_WEB_PORT=""
fi

# --yes 首次安装必须说清域名还是 IP
if [ "$ASSUME_YES" = 1 ] && [ "$EXISTING" != 1 ] && [ -z "$USE_DOMAIN" ]; then
  die "首次安装用 --yes 必须同时给 --domain 域名 或 --ip。例：bash install.sh --ip --yes，或 bash install.sh --domain home.example.com --yes"
fi
if [ "$CLI_BEHIND" = 1 ] && [ "$CLI_DOMAIN" != 1 ] && [ "$OLD_USE_DOMAIN" != 1 ]; then
  if [ "$ASSUME_YES" = 1 ]; then
    die "--behind-proxy 必须配合域名：bash install.sh --domain 你的域名 --behind-proxy --port 18082 --yes"
  fi
  USE_DOMAIN=1 # 互动模式：接下来会问域名
fi

# 已有安装：最前面展示并确认
if [ "$EXISTING" = 1 ]; then
  say "检测到已有安装"
  echo "当前设置："
  if [ "$OLD_USE_DOMAIN" = 1 ]; then
    echo "  访问：https://$OLD_HOST$([ "$OLD_BEHIND" = 1 ] && echo "（本机反代，监听 127.0.0.1:${OLD_WEB_PORT:-?}）" || echo "（域名直连）")"
  else
    echo "  访问：http://$OLD_HOST${OLD_PUBLIC_PORT:+:$OLD_PUBLIC_PORT}（IP 模式）"
  fi
  echo "  国家：${OLD_COUNTRIES:-未设置}；每国 ${OLD_PER:-6} 条；每 ${OLD_REFRESH:-45} 分钟拉新"
  echo "  池子：$([ "$OLD_POOL" = ab ] && echo '池 A + 池 B' || echo '只用池 A')"
  echo "继续会保留 UUID、订阅 token 和管理员密码，每一步直接回车沿用上面的设置。"
  if [ "$ASSUME_YES" != 1 ]; then
    ask_yes_no "继续吗" y || { echo "已取消，现有安装未改动。"; exit 0; }
  fi
fi

# ---------- Docker 预检 ----------
install_docker() {
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then return 0; fi
  say "正在安装 Docker 和 Docker Compose……"
  if command -v apt-get >/dev/null; then
    if ! pkg_install docker.io docker-compose-v2; then
      warn "系统源里可能没有 docker-compose-v2，正在只装 Docker 本体再检查……"
      pkg_install docker.io || true
    fi
  elif command -v dnf >/dev/null || command -v yum >/dev/null; then
    pkg_install docker docker-compose-plugin || pkg_install docker || true
  else
    die "暂不支持自动安装 Docker 的系统。请按 Docker 官方文档手动安装 Docker Engine 和 Compose 插件后，再重跑 bash install.sh。"
  fi
  if command -v systemctl >/dev/null; then $SUDO systemctl enable --now docker >/dev/null 2>&1 || true; fi
  if ! command -v docker >/dev/null; then
    die "Docker 没装上。下一步：按 https://docs.docker.com/engine/install/ 用官方源安装 Docker Engine，装完重跑 bash install.sh。"
  fi
  if ! docker compose version >/dev/null 2>&1 && ! $SUDO docker compose version >/dev/null 2>&1; then
    die "Docker 装好了，但缺 Compose 插件。下一步：Ubuntu/Debian 先试 sudo apt-get install -y docker-compose-v2；没有这个包就按 https://docs.docker.com/compose/install/linux/ 手动装 Compose 插件，装完重跑 bash install.sh。"
  fi
}
install_docker
# daemon 是否在跑、当前用户能否用 docker
if docker info >/dev/null 2>&1; then
  DOCKER_CMD="docker"
elif [ -n "$SUDO" ] && $SUDO docker info >/dev/null 2>&1; then
  DOCKER_CMD="sudo docker"
else
  warn "Docker 服务好像没启动，正在尝试启动……"
  if command -v systemctl >/dev/null; then $SUDO systemctl start docker >/dev/null 2>&1 || true
  elif command -v service >/dev/null; then $SUDO service docker start >/dev/null 2>&1 || true; fi
  sleep 2
  if docker info >/dev/null 2>&1; then DOCKER_CMD="docker"
  elif [ -n "$SUDO" ] && $SUDO docker info >/dev/null 2>&1; then DOCKER_CMD="sudo docker"
  else
    die "Docker 服务启动失败。下一步：运行 sudo systemctl status docker 看原因，修好后重跑 bash install.sh。"
  fi
fi
# 自己容器占用的端口不算"被别人占用"
OWN_PORTS="$($DOCKER_CMD ps --filter 'name=^/jiakuanyun-web$' --format '{{.Ports}}' 2>/dev/null \
  | grep -oE ':[0-9]+->' | tr -cd '0-9\n' | tr '\n' ' ' || true)"
if [ -z "$(trim "$OWN_PORTS")" ] && $DOCKER_CMD ps -a --filter 'name=^/jiakuanyun-web$' --format '{{.Names}}' 2>/dev/null | grep -q jiakuanyun-web; then
  OWN_PORTS="$OLD_WEB_PORT $OLD_HTTPS_PORT"
fi
OWN_PORTS="$(trim "$OWN_PORTS")"

# ---------- 公网 IP ----------
PUBLIC_IP=""
for url in https://api.ipify.org https://icanhazip.com; do
  cand="$(curl -fsSL --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
  if valid_ipv4 "$cand"; then PUBLIC_IP="$cand"; break; fi
done

say "家宽云安装向导"
[ -n "$PUBLIC_IP" ] && echo "检测到 VPS 公网 IP：$PUBLIC_IP" || warn "没检测到公网 IP（网络或接口问题）。"

# ---------- 域名还是 IP ----------
if [ -z "$USE_DOMAIN" ]; then
  if [ -n "$OLD_USE_DOMAIN" ]; then DEF_YN=$([ "$OLD_USE_DOMAIN" = 1 ] && echo y || echo n); else DEF_YN=y; fi
  if ask_yes_no "你有已经解析到这台 VPS 的域名吗" "$DEF_YN"; then USE_DOMAIN=1; else USE_DOMAIN=0; fi
fi

WEB_BIND="0.0.0.0"; HTTPS_BIND="127.0.0.1"; HTTPS_PORT=18443
if [ "$USE_DOMAIN" = 1 ]; then
  # 域名输入（校验循环）
  while true; do
    if [ -z "$DOMAIN" ]; then DOMAIN="$(ask '请输入域名，例如 home.example.com' "$OLD_DOMAIN")"; fi
    DOMAIN="$(normalize_domain "$(trim "$DOMAIN")")"
    if valid_domain "$DOMAIN"; then break; fi
    if [ "$ASSUME_YES" = 1 ]; then die "域名格式不正确：$DOMAIN（例：home.example.com）"; fi
    warn "域名格式不正确：$DOMAIN。请输入完整域名，例如 home.example.com（不要带 http:// 和路径）。" >&2
    DOMAIN=""
  done
  # DNS 检查（没检测到公网 IP 时跳过对比）
  if [ -n "$PUBLIC_IP" ]; then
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
      warn "解析没生效时 HTTPS 证书也签不下来，网站暂时打不开。"
      if [ "$ASSUME_YES" = 1 ]; then
        warn "--yes 模式：继续安装，DNS 生效后网站自动可用。"
      elif ! ask_yes_no "解析还没生效，仍要继续安装吗" n; then
        echo "先去改 DNS，生效后重新运行 bash install.sh"; exit 0
      fi
    fi
  fi
  PUBLIC_HOST="$DOMAIN"; PUBLIC_SCHEME="https"; PUBLIC_PORT=443

  # 直连还是反代
  if [ "$CLI_BEHIND" != 1 ]; then
    if [ "$OLD_BEHIND" = 1 ] && [ "$OLD_DOMAIN" = "$DOMAIN" ]; then
      BEHIND_PROXY=1
    elif port_taken_by_other 80 || port_taken_by_other 443; then
      taken=""
      port_taken_by_other 80 && taken="80"
      port_taken_by_other 443 && taken="${taken:+$taken 和 }443"
      warn "检测到 $taken 端口已被其他程序占用（不是家宽云自己的），域名直连用不了。"
      echo "  1) 改用本机反代模式：家宽云只监听本机端口，你现有的 Nginx/Caddy 再转发进来"
      echo "  2) 退出：先停掉占用 $taken 的程序，或换一台机器，再重跑"
      if [ "$ASSUME_YES" = 1 ]; then
        die "$taken 端口被占用，域名直连无法安装。要用反代模式请加参数：--behind-proxy --port 18082；或先释放 $taken 端口。"
      fi
      choice="$(ask_choice '请选择，输入 1 或 2' '2' '2')"
      if [ "$choice" = 1 ]; then BEHIND_PROXY=1
      else echo "已退出，现有程序未改动。释放端口后重跑 bash install.sh。"; exit 0; fi
    else
      BEHIND_PROXY=0
    fi
  fi
  if [ "$BEHIND_PROXY" = 1 ]; then
    if [ "$CLI_PORT" = 1 ]; then
      if valid_port_value "$WEB_PORT" && ! port_taken_by_other "$WEB_PORT"; then :;
      elif [ "$ASSUME_YES" = 1 ]; then die "--port $WEB_PORT 不可用（格式不对、是保留端口、或已被占用）。"
      else WEB_PORT="$(ask_port '本机监听端口' "$WEB_PORT")"; fi
    else
      DEF_PORT=18082; [ "$OLD_BEHIND" = 1 ] && [ -n "$OLD_WEB_PORT" ] && DEF_PORT="$OLD_WEB_PORT"
      WEB_PORT="$(ask_port '本机监听端口' "$DEF_PORT")"
    fi
    WEB_BIND="127.0.0.1"; HTTPS_BIND="127.0.0.1"; HTTPS_PORT=18443
  else
    if [ "$CLI_PORT" = 1 ]; then
      die "域名直连模式固定用 80/443，不能传 --port。想用自定义端口：加 --behind-proxy 走反代模式，或改用 --ip 模式。"
    fi
    WEB_PORT=80; WEB_BIND="0.0.0.0"; HTTPS_BIND="0.0.0.0"; HTTPS_PORT=443
    warn "提醒：请在 VPS 面板防火墙/安全组放行 80 和 443 端口（协议 tcp，来源 0.0.0.0/0），否则网站打不开、证书也签不下来。"
  fi
else
  # IP 模式
  if [ -z "$PUBLIC_IP" ]; then
    if [ "$OLD_USE_DOMAIN" = 0 ] && valid_ipv4 "$OLD_HOST"; then
      PUBLIC_IP="$OLD_HOST"; warn "没检测到公网 IP，沿用旧设置的 IP：$PUBLIC_IP"
    else
      die "无法检测 VPS 公网 IP，IP 模式装不了。检查网络后重跑，或改用域名模式：bash install.sh --domain 你的域名"
    fi
  fi
  warn "警告：IP 模式是明文 HTTP，订阅链接和管理员密码在网络上不加密。"
  warn "只建议临时测试，尽快绑域名（重跑 bash install.sh 选域名即可，订阅 token 不变）。"
  PUBLIC_HOST="$PUBLIC_IP"; PUBLIC_SCHEME="http"; BEHIND_PROXY=0
  if [ "$CLI_PORT" = 1 ]; then
    if valid_port_value "$WEB_PORT" && ! port_taken_by_other "$WEB_PORT"; then :;
    elif [ "$ASSUME_YES" = 1 ]; then die "--port $WEB_PORT 不可用（格式不对、是保留端口、或已被占用）。"
    else WEB_PORT="$(ask_port '网站端口' "$WEB_PORT")"; fi
  else
    DEF_PORT=80; [ "$OLD_USE_DOMAIN" = 0 ] && [ -n "$OLD_WEB_PORT" ] && DEF_PORT="$OLD_WEB_PORT"
    WEB_PORT="$(ask_port '网站端口' "$DEF_PORT")"
  fi
  PUBLIC_PORT="$WEB_PORT"; WEB_BIND="0.0.0.0"; HTTPS_BIND="127.0.0.1"; HTTPS_PORT=18443
  warn "提醒：请在 VPS 面板防火墙/安全组放行 $WEB_PORT 端口（协议 tcp，来源 0.0.0.0/0），否则网站打不开。"
fi

# ---------- 国家 / 线路数 / 拉新间隔（校验循环） ----------
while true; do
  if [ -z "$COUNTRIES" ]; then
    COUNTRIES="$(ask '要挖哪些国家，代码逗号分隔' "${OLD_COUNTRIES:-JP,KR,US,TH,VN}")"
  fi
  if NORM="$(normalize_countries "$COUNTRIES")"; then COUNTRIES="$NORM"; break; fi
  if [ "$ASSUME_YES" = 1 ]; then die "国家列表不正确：$COUNTRIES（2 字母代码、逗号分隔、最多 15 个，如 JP,KR,US）"; fi
  warn "国家列表不正确：请输入 2 字母国家代码，逗号分隔，最多 15 个，例如 JP,KR,US,TH,VN。" >&2
  COUNTRIES=""
done
if [ -z "$PER_COUNTRY" ]; then PER_COUNTRY="${OLD_PER:-6}"; fi
PER_COUNTRY="$(ask_number '每个国家保留几条线路' "$PER_COUNTRY" 1 6 '每国线路数请输入 1-6 的数字。')"
if [ -z "$REFRESH_MINUTES" ]; then REFRESH_MINUTES="${OLD_REFRESH:-45}"; fi
REFRESH_MINUTES="$(ask_number '每隔多少分钟拉新换血' "$REFRESH_MINUTES" 5 10080 '拉新间隔请输入至少 5 的数字（分钟）。')"

# ---------- 管理员密码 ----------
read_secret() { # $1=提示；结果放 REPLY_LINE；EOF 中止
  REPLY_LINE=""
  if ! IFS= read -r -s -p "$1" REPLY_LINE; then
    echo
    [ -n "$REPLY_LINE" ] || die "输入中断（EOF），安装已取消。"
  else
    echo
  fi
}
ask_admin_password() {
  local p2
  echo
  say "设置管理员密码"
  echo "管理员密码用来登录网站看订阅链接。"
  echo "自己设置一个并记好，直接回车自动生成。"
  while true; do
    read_secret "请设置管理员密码（直接回车则自动生成一个）："
    ADMIN_PASSWORD="$REPLY_LINE"
    if [ -z "$ADMIN_PASSWORD" ]; then
      ADMIN_PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(12))')"
      ADMIN_PASSWORD_GENERATED=1
      echo "已自动生成管理员密码，安装结束时会显示，请保存好。"
      break
    fi
    if [ "${#ADMIN_PASSWORD}" -lt 6 ]; then
      warn "密码太短，至少 6 位，请重新设置。"; continue
    fi
    read_secret "请再输入一次确认："; p2="$REPLY_LINE"
    if [ "$ADMIN_PASSWORD" = "$p2" ]; then ADMIN_PASSWORD_GENERATED=0; break; fi
    warn "两次输入不一致，请重新设置。"
  done
}
if [ "$EXISTING" != 1 ]; then
  if [ "$ASSUME_YES" = 1 ]; then
    ADMIN_PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(12))')"
    ADMIN_PASSWORD_GENERATED=1
  else
    ask_admin_password
  fi
elif [ "$ASSUME_YES" != 1 ]; then
  if ask_yes_no "要修改管理员密码吗" n; then ask_admin_password; fi
fi

# ---------- 选择模式：只用池 A，还是池 A+池 B ----------
if [ -z "$POOL_MODE" ]; then
  if [ -n "$OLD_POOL" ]; then POOL_MODE="$OLD_POOL"
  elif [ "$ASSUME_YES" = 1 ]; then POOL_MODE="a"; fi
  if [ "$ASSUME_YES" != 1 ]; then
    DEFAULT_CHOICE=1; [ "$POOL_MODE" = "ab" ] && DEFAULT_CHOICE=2
    say "选择模式"
    echo "  1) 只用池 A（推荐）"
    echo "     志愿者家庭宽带出口，零风险，不用任何第三方账号"
    echo "  2) 池 A + 池 B"
    echo "     多一条 Cloudflare 借出口节点，有风险，下一步会说明"
    choice="$(ask_choice '请选择模式，输入 1 或 2' "$DEFAULT_CHOICE" '2')"
    case "$choice" in
      1) POOL_MODE="a";;
      2) POOL_MODE="ab";;
      *) warn "请输入 1 或 2"; POOL_MODE="a";;
    esac
  fi
fi

# ---------- 池 B 凭据 ----------
cf_risk_text() {
  say "Cloudflare 借出口（池 B）——先看风险"
  warn "池 B 的前台会部署到你自己的 Cloudflare 账号上（免费 Pages 项目）。"
  warn "Cloudflare 条款不允许把 Pages/Workers 当代理用：有被自动系统判为网络滥用、项目被删、甚至账号受限的可能。"
  warn "强烈建议用一个单独注册的小号，不要用绑了重要域名的主账号。"
  warn "真被封了也不用慌：换个小号，重新运行 bash install.sh 填新账号即可，池 A 不受影响。"
  echo "低风险策略（脚本自动执行）：前台只部署一次、尽量少改；落地还活着绝不换；"
  echo "重部署最多每 24 小时一次；部署被拒后冷却 7 天不再尝试。宁可节点暂时下线，也不连环触发风控。"
  echo
  echo "需要：Cloudflare 账号 ID（控制台右侧栏可看）和一个带 Pages 编辑权限的 API Token"
  echo "（控制台 My Profile -> API Tokens -> Create Token，权限选 Account -> Cloudflare Pages: Edit）。"
}
# Token 格式：新版 cfut_/cfat_ 开头共约 53 字符，旧版 40 字符字母数字。
# 粘贴时多带 Bearer/引号/示例命令会让长度翻倍，Cloudflare 直接 403，
# 所以在写入 config 前就拦下，让用户重粘，而不是部署失败才发现。
valid_cf_token() {
  local t="$1"
  case "$t" in
    cfut_*|cfat_*) [ "${#t}" -ge 45 ] && [ "${#t}" -le 60 ] ;;
    *) [[ "$t" =~ ^[A-Za-z0-9_-]{40}$ ]] ;;
  esac
}
cf_token_hint() {
  warn "这个 Token 格式不对（长度 ${#1}）。只复制 cfut_ 开头那一串本身，不要带 Bearer、引号或示例命令。"
}
cf_prompt_credentials() { # 填 CF_ACCOUNT_ID/CF_API_TOKEN；回车跳过返回 1
  CF_ACCOUNT_ID="$(ask 'Cloudflare 账号 ID（直接回车跳过 = 只用池 A）' '')"
  [ -n "$CF_ACCOUNT_ID" ] || return 1
  while true; do
    read_secret "Cloudflare API Token："
    CF_API_TOKEN="$(trim "$REPLY_LINE")"
    if [ -z "$CF_API_TOKEN" ]; then
      warn "Token 不能为空。实在没有就按 Ctrl+C 取消，或先去 Cloudflare 控制台创建。"
    elif valid_cf_token "$CF_API_TOKEN"; then return 0
    else cf_token_hint "$CF_API_TOKEN"; fi
  done
}
if [ "$POOL_MODE" = "ab" ]; then
  if [ "$CLI_CF_ACCOUNT" = 1 ] || [ "$CLI_CF_TOKEN" = 1 ]; then
    # 命令行给了凭据：缺哪样补哪样（互动）/报错（--yes 且无旧凭据可补）
    if [ -z "$CF_ACCOUNT_ID" ]; then
      if [ "$HAS_OLD_CF" = 1 ]; then CF_ACCOUNT_ID="$OLD_CF_ACCOUNT"
      elif [ "$ASSUME_YES" = 1 ]; then die "给了 --cf-token 但缺 --cf-account，请两个一起给。"
      else CF_ACCOUNT_ID="$(ask 'Cloudflare 账号 ID' '')"; fi
    fi
    if [ -z "$CF_API_TOKEN" ]; then
      if [ "$ASSUME_YES" = 1 ]; then
        [ "$HAS_OLD_CF" = 1 ] && [ "$CF_ACCOUNT_ID" = "$OLD_CF_ACCOUNT" ] && CF_KEEP=1 \
          || die "给了 --cf-account 但缺 --cf-token，请两个一起给。"
      else
        while true; do
          read_secret "Cloudflare API Token："; CF_API_TOKEN="$(trim "$REPLY_LINE")"
          [ -n "$CF_API_TOKEN" ] || { warn "Token 不能为空。"; continue; }
          valid_cf_token "$CF_API_TOKEN" && break
          cf_token_hint "$CF_API_TOKEN"
        done
      fi
    fi
    [ -n "$CF_ACCOUNT_ID" ] || die "Cloudflare 账号 ID 不能为空。"
    if [ "$CF_KEEP" != 1 ]; then
      [ -n "$CF_API_TOKEN" ] || die "Cloudflare API Token 不能为空。"
      CF_API_TOKEN="$(trim "$CF_API_TOKEN")"
      valid_cf_token "$CF_API_TOKEN" || die "Cloudflare API Token 格式不对（长度 ${#CF_API_TOKEN}）。只复制 cfut_ 开头那一串本身，不要带 Bearer、引号或示例命令。"
      # 换了账号或新给了 token：清掉旧部署状态，避免指向旧账号的项目
      if [ "$HAS_OLD_CF" = 1 ]; then CF_CHANGED=1; fi
    fi
  elif [ "$HAS_OLD_CF" = 1 ]; then
    if [ "$ASSUME_YES" = 1 ]; then
      CF_KEEP=1; echo "池 B：沿用已保存的 Cloudflare 账号（$OLD_CF_ACCOUNT）。"
    else
      say "池 B 已有 Cloudflare 账号：$OLD_CF_ACCOUNT"
      echo "  1) 沿用这个账号（推荐）"
      echo "  2) 更换账号（会清掉旧部署状态，重新部署前台）"
      echo "  3) 关闭池 B（清除已保存的 CF 凭据，只用池 A）"
      choice="$(ask_choice '请选择，输入 1、2 或 3' '1' '3')"
      case "$choice" in
        1) CF_KEEP=1;;
        2) cf_risk_text
           if cf_prompt_credentials; then CF_CHANGED=1
           else warn "没填新账号，沿用旧账号。"; CF_KEEP=1; CF_ACCOUNT_ID=""; CF_API_TOKEN=""; fi;;
        3) POOL_MODE="a"; CF_CLEAR=1; warn "已关闭池 B，将清除已保存的 CF 凭据。";;
        *) CF_KEEP=1;;
      esac
    fi
  else
    if [ "$ASSUME_YES" = 1 ]; then
      warn "已选池 A+池 B，但没给 --cf-account/--cf-token：池 B 只挖矿不部署节点，补上参数重跑脚本即可启用。"
    else
      cf_risk_text
      echo "直接回车跳过 = 只用池 A，以后重跑脚本可再补。"
      if ! cf_prompt_credentials; then
        warn "没填 CF 账号，改为只用池 A。"
        POOL_MODE="a"; CF_ACCOUNT_ID=""; CF_API_TOKEN=""
      fi
    fi
  fi
fi

# ---------- 摘要确认 ----------
say "安装摘要"
echo "访问地址：$PUBLIC_SCHEME://$PUBLIC_HOST$([ "$PUBLIC_PORT" = 443 ] || [ "$PUBLIC_PORT" = 80 ] && echo '' || echo ":$PUBLIC_PORT")"
echo "国家：$COUNTRIES；每国 $PER_COUNTRY 条；每 $REFRESH_MINUTES 分钟拉新"
echo "模式：$([ "$BEHIND_PROXY" = 1 ] && echo "本机反代 127.0.0.1:$WEB_PORT" || echo "直接对外（端口 $WEB_PORT）")"
if [ "$POOL_MODE" = "ab" ]; then
  echo "池子：池 A + 池 B（CF 借出口，账号 ${CF_ACCOUNT_ID:-${OLD_CF_ACCOUNT:-未填}}）"
else
  echo "池子：只用池 A（志愿者家宽）"
fi
if [ "$ASSUME_YES" != 1 ]; then
  ask_yes_no "确认开始安装吗" y || { echo "已取消，未改动现有安装。"; exit 0; }
fi

# ---------- 写配置 ----------
mkdir -p data 2>/dev/null || $SUDO mkdir -p data
fix_project_permissions
if [ "$USE_DOMAIN" = 1 ] && [ "$BEHIND_PROXY" != 1 ]; then CADDY_SITE="$DOMAIN"; else CADDY_SITE=":8080"; fi
PUBLIC_HOST="$PUBLIC_HOST" PUBLIC_SCHEME="$PUBLIC_SCHEME" PUBLIC_PORT="$PUBLIC_PORT" \
COUNTRIES="$COUNTRIES" PER_COUNTRY="$PER_COUNTRY" REFRESH_MINUTES="$REFRESH_MINUTES" CADDY_SITE="$CADDY_SITE" \
ADMIN_PASSWORD="$ADMIN_PASSWORD" CF_ACCOUNT_ID="$CF_ACCOUNT_ID" CF_API_TOKEN="$CF_API_TOKEN" \
POOL_MODE="$POOL_MODE" CF_CHANGED="$CF_CHANGED" CF_CLEAR="$CF_CLEAR" python3 <<'PY'
import hashlib,json,os,secrets,uuid
path='data/config.json'
try:
    cfg=json.load(open(path))
    if not isinstance(cfg,dict): cfg={}
except Exception:
    cfg={}
cfg.update({
 'public_host':os.environ['PUBLIC_HOST'],'public_scheme':os.environ['PUBLIC_SCHEME'],
 'public_port':int(os.environ['PUBLIC_PORT']),'countries':os.environ['COUNTRIES'].split(','),
 'per_country':int(os.environ['PER_COUNTRY']),'refresh_minutes':int(os.environ['REFRESH_MINUTES']),
 'caddy_site':os.environ.get('CADDY_SITE') or ':8080'})
cfg.setdefault('uuid',str(uuid.uuid4()))
cfg.setdefault('sub_token',secrets.token_urlsafe(24))
cfg.setdefault('controller_secret',secrets.token_urlsafe(32))
cfg['pool_mode']=os.environ.get('POOL_MODE') if os.environ.get('POOL_MODE') in ('a','ab') else 'a'
# 换 CF 账号/关闭池 B：清掉旧部署状态，避免指向旧账号的 Pages 项目
if os.environ.get('CF_CHANGED')=='1' or os.environ.get('CF_CLEAR')=='1':
    cfg['cf_blocked_at']=0
    cfg['cf_deployed_at']=0
    cfg['cf_pages_host']=''
    cfg['cf_proxyip']=''
    cfg['cf_pages_project']=''
if os.environ.get('CF_CLEAR')=='1':
    cfg['cf_account_id']=''
    cfg['cf_api_token']=''
else:
    if os.environ.get('CF_ACCOUNT_ID'): cfg['cf_account_id']=os.environ['CF_ACCOUNT_ID']
    if os.environ.get('CF_API_TOKEN'): cfg['cf_api_token']=os.environ['CF_API_TOKEN']
password=os.environ.get('ADMIN_PASSWORD') or ''
if password:
    salt=secrets.token_bytes(16); iterations=240000
    digest=hashlib.pbkdf2_hmac('sha256',password.encode(),salt,iterations)
    cfg['admin_password_hash']=f"sha256${iterations}${salt.hex()}${digest.hex()}"
    # 改密码让旧登录 cookie 失效
    try: cfg['session_version']=int(cfg.get('session_version') or 1)+1
    except Exception: cfg['session_version']=2
with open(path,'w') as f:
    json.dump(cfg,f,ensure_ascii=False,indent=2)
os.chmod(path,0o600)
PY

python3 - "$COUNTRIES" "$CADDY_SITE" <<'PY'
import sys
countries=sys.argv[1].split(','); site=sys.argv[2]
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
# 容器内端口固定 8080/8443，宿主机由 compose 映射（80->8080、443->8443 等）
text="{\n    admin 0.0.0.0:2019\n    http_port 8080\n    https_port 8443\n}\n"+f"{site} {{\n{body}}}\n"
open('data/Caddyfile','w').write(text)
PY

cat > .env <<EOF
WEB_BIND=$WEB_BIND
WEB_PORT=$WEB_PORT
HTTPS_BIND=$HTTPS_BIND
HTTPS_PORT=$HTTPS_PORT
EOF
chmod 600 .env data/config.json
if [ -n "$SUDO" ]; then
  $SUDO chown "$(id -u):$(id -g)" .env data/config.json data/Caddyfile 2>/dev/null || true
  $SUDO chown "$(id -u):$(id -g)" data 2>/dev/null || true
fi

# ---------- 启动与健康检查 ----------
say "正在启动服务，第一次挖家宽可能需要几分钟……"
if ! $DOCKER_CMD compose up -d --build; then
  warn "容器启动失败。当前状态："
  $DOCKER_CMD compose ps || true
  warn "最近日志："
  $DOCKER_CMD compose logs --tail=30 app core web || true
  die "启动失败。常见原因：端口被占用、面板防火墙没放行、Docker 服务异常。看上面日志，修好后重跑 bash install.sh。"
fi
HEALTH_OK=0
for i in $(seq 1 60); do
  if curl -fsS --max-time 3 "http://127.0.0.1:$WEB_PORT/health" >/dev/null 2>&1; then HEALTH_OK=1; break; fi
  sleep 2
done
if [ "$HEALTH_OK" != 1 ]; then
  warn "服务 2 分钟内没起来。当前状态："
  $DOCKER_CMD compose ps || true
  warn "最近日志："
  $DOCKER_CMD compose logs --tail=30 app core web || true
  die "健康检查失败，安装未完成。常见原因：1) 面板防火墙/安全组没放行端口；2) 域名解析还没生效；3) 端口被其他程序占用；4) 机器内存太小。修好后重跑 bash install.sh（设置会沿用）。"
fi
$DOCKER_CMD compose ps

# 等第一轮挖矿（最多 3 分钟）；接口要登录就跳过等待
say "服务已起来，正在等第一轮挖家宽（最多等 3 分钟）……"
MINING_DONE=0; MINING_SKIP=0
for i in $(seq 1 36); do
  RESP="$(curl -s --max-time 5 -w '\n%{http_code}' "http://127.0.0.1:$WEB_PORT/api/status" 2>/dev/null || true)"
  CODE="$(printf '%s' "$RESP" | tail -1)"
  if [ "$CODE" = 401 ] || [ "$CODE" = 403 ]; then MINING_SKIP=1; break; fi
  UPDATED="$(printf '%s' "$RESP" | sed '$d' | python3 -c 'import json,sys
try: print(int(json.load(sys.stdin).get("updated_at") or 0))
except Exception: print(0)' 2>/dev/null || echo 0)"
  if [ "${UPDATED:-0}" -gt 0 ] 2>/dev/null; then MINING_DONE=1; break; fi
  sleep 5
done
if [ "$MINING_DONE" = 1 ]; then
  echo "第一轮挖矿已完成，节点已进入订阅。"
elif [ "$MINING_SKIP" = 1 ]; then
  warn "状态接口需要管理员登录，跳过等待。第一次挖矿可能还要几分钟，稍后在客户端更新订阅即可。"
else
  warn "还在第一次挖矿，节点可能还没就绪。等几分钟后在客户端更新订阅，不要急着删了重装。"
fi

# ---------- 最终输出 ----------
BASE="$PUBLIC_SCHEME://$PUBLIC_HOST"
if [ "$PUBLIC_PORT" != 443 ] && [ "$PUBLIC_PORT" != 80 ]; then BASE="$BASE:$PUBLIC_PORT"; fi
TOKEN="$(python3 -c 'import json;print(json.load(open("data/config.json"))["sub_token"])')"
say "安装完成"
echo "网站：$BASE"
echo "小火箭订阅：$BASE/sub/$TOKEN"
echo "Clash Meta 订阅：$BASE/clash/$TOKEN"
if [ "$ADMIN_PASSWORD_GENERATED" = 1 ] && [ -n "$ADMIN_PASSWORD" ]; then
  echo "管理员密码（自动生成）：$ADMIN_PASSWORD（请保存好）"
fi
warn "订阅链接和管理员密码不要截图公开，泄露了别人能用你的节点。"
if [ "$USE_DOMAIN" = 1 ] && [ "$BEHIND_PROXY" != 1 ]; then
  echo "别忘了在 VPS 面板防火墙/安全组放行 80 和 443 端口。"
elif [ "$USE_DOMAIN" != 1 ]; then
  echo "别忘了在 VPS 面板防火墙/安全组放行 $WEB_PORT 端口。"
  warn "再次提醒：IP 模式是明文 HTTP，仅临时测试，尽快绑域名。"
fi
if [ "$BEHIND_PROXY" = 1 ]; then
  echo "反代模式：请把现有 Nginx/Caddy 的 $DOMAIN 转发到 http://127.0.0.1:$WEB_PORT，并保留 WebSocket Upgrade。"
fi
echo "查看日志：$DOCKER_CMD compose logs -f app core web"
echo "更新：git pull 后重跑 bash install.sh（设置和订阅不变）"
echo "卸载（只删本项目）：$DOCKER_CMD compose down -v --rmi all，然后删除本目录。不要用 docker system prune，那会删机器上其他项目。"
