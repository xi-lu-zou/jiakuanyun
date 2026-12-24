#!/usr/bin/env bash
# 家宽云本地验收：bash scripts/verify.sh
# 检查容器状态、网站健康、最近刷新、订阅节点数。输出中文，失败给原因。
# 不会打印订阅 token 或带 token 的链接。
set -uo pipefail
cd "$(dirname "$0")/.."

FAIL=0
ok()   { echo "✅ $*"; }
warn() { echo "⚠️  $*"; }
bad()  { echo "❌ $*"; FAIL=1; }

# ---------- docker 命令（自动 sudo 回退） ----------
DOCKER=(docker)
if ! docker info >/dev/null 2>&1; then
  if command -v sudo >/dev/null 2>&1 && sudo -n docker info >/dev/null 2>&1; then
    DOCKER=(sudo docker)
  elif command -v sudo >/dev/null 2>&1; then
    # sudo 需要密码时也先试，失败会在下面报出来
    DOCKER=(sudo docker)
  fi
fi
if ! command -v docker >/dev/null 2>&1; then
  bad "没找到 docker 命令，请先确认 Docker 已安装。"
  exit 1
fi

# ---------- 读 .env 和 data/config.json 判断模式 ----------
env_get() { sed -n "s/^$1=//p" .env 2>/dev/null | tail -n1; }
WEB_BIND="$(env_get WEB_BIND)"; WEB_PORT="$(env_get WEB_PORT)"
WEB_BIND="${WEB_BIND:-0.0.0.0}"; WEB_PORT="${WEB_PORT:-80}"

# 用 python3 读 config，只输出需要的字段，不输出 token 本身到终端之外的任何地方
CFG="$(python3 - <<'PY' 2>/dev/null
import json
try:
    c = json.load(open("data/config.json"))
except Exception:
    c = {}
print(c.get("public_host", ""))
print(c.get("public_scheme", ""))
print(c.get("public_port", ""))
print(",".join(c.get("countries") or []))
print(c.get("refresh_minutes", 45))
print("1" if c.get("sub_token") else "0")
PY
)"
PUBLIC_HOST="$(printf '%s\n' "$CFG" | sed -n 1p)"
PUBLIC_SCHEME="$(printf '%s\n' "$CFG" | sed -n 2p)"
PUBLIC_PORT="$(printf '%s\n' "$CFG" | sed -n 3p)"
COUNTRIES="$(printf '%s\n' "$CFG" | sed -n 4p)"
REFRESH_MINUTES="$(printf '%s\n' "$CFG" | sed -n 5p)"; REFRESH_MINUTES="${REFRESH_MINUTES:-45}"
HAS_TOKEN="$(printf '%s\n' "$CFG" | sed -n 6p)"

if [ -z "$PUBLIC_HOST" ]; then
  bad "读不到 data/config.json（或里面没有 public_host）。可能还没装完，先跑 bash install.sh。"
  MODE="未知"
elif [ "$PUBLIC_SCHEME" = "https" ] && [ "$WEB_BIND" = "127.0.0.1" ]; then
  MODE="反代模式（本机 127.0.0.1:$WEB_PORT，由你已有的 Nginx/Caddy 转发）"
elif [ "$PUBLIC_SCHEME" = "https" ]; then
  MODE="域名模式（https://$PUBLIC_HOST）"
else
  MODE="IP 模式（http://$PUBLIC_HOST:$PUBLIC_PORT，明文，尽快绑域名）"
fi
echo "== 家宽云验收 =="
echo "模式：$MODE"
[ -n "$COUNTRIES" ] && echo "挖取国家：$COUNTRIES，每 $REFRESH_MINUTES 分钟拉新"

fetch() { # fetch <path>，失败返回非 0，不打印 URL（可能带 token）
  local path="$1"
  if [ "$PUBLIC_SCHEME" = "https" ] && [ "$WEB_BIND" != "127.0.0.1" ] && [ -n "$PUBLIC_HOST" ]; then
    curl -fsS --max-time 15 -k --resolve "$PUBLIC_HOST:443:127.0.0.1" "https://$PUBLIC_HOST$path" 2>/dev/null
  else
    curl -fsS --max-time 15 "http://127.0.0.1:$WEB_PORT$path" 2>/dev/null
  fi
}

# ---------- 容器状态 ----------
echo
echo "== 容器状态 =="
PS_OUT="$("${DOCKER[@]}" compose ps --format '{{.Name}} {{.State}} {{.Status}}' 2>/dev/null)"
if [ -z "$PS_OUT" ]; then
  # 老版本 compose 不支持 --format，退回普通输出
  PS_OUT="$("${DOCKER[@]}" compose ps 2>/dev/null)"
fi
if [ -z "$PS_OUT" ]; then
  bad "docker compose ps 没输出：容器可能没启动，或当前用户没权限（试试 sudo bash scripts/verify.sh）。启动命令：docker compose up -d"
else
  echo "$PS_OUT"
  for name in jiakuanyun-core jiakuanyun-app jiakuanyun-web; do
    line="$(printf '%s\n' "$PS_OUT" | grep "$name" || true)"
    if [ -z "$line" ]; then
      bad "$name 不存在。重新运行 bash install.sh，或 docker compose up -d。"
    elif printf '%s' "$line" | grep -qiE 'running|up'; then
      if printf '%s' "$line" | grep -qi 'unhealthy'; then
        warn "$name 在运行但健康检查未通过。刚启动时正常（core 要等 app 生成配置、第一次挖矿要几分钟）；超过 10 分钟还这样，看日志：docker compose logs --tail=50 ${name#jiakuanyun-}"
      else
        ok "$name 运行中"
      fi
    else
      bad "$name 没在运行（状态见上）。看日志找原因：docker compose logs --tail=50 ${name#jiakuanyun-}"
    fi
  done
fi

# ---------- 网站健康 ----------
echo
echo "== 网站健康 =="
HEALTH="$(fetch /health || true)"
if printf '%s' "$HEALTH" | grep -q '"ok"'; then
  ok "网站 /health 正常：$HEALTH"
else
  bad "网站 /health 不通。本机都打不开先查容器和日志（docker compose logs -f app web）；本机通、外网不通是 VPS 面板防火墙/安全组没放行端口（协议 tcp、来源 0.0.0.0/0、端口填你选的网站端口）。"
fi

# ---------- 国家与最近刷新 ----------
echo
echo "== 国家与最近刷新 =="
STATUS="$(fetch /api/status || true)"
if [ -z "$STATUS" ]; then
  bad "读不到 /api/status，app 可能还没起来。等一两分钟再跑本脚本，或看日志：docker compose logs -f app"
else
  printf '%s' "$STATUS" | REFRESH_MINUTES="$REFRESH_MINUTES" python3 -c '
import json, os, sys, time
try:
    s = json.load(sys.stdin)
except Exception:
    print("❌ /api/status 返回的不是 JSON，app 可能异常，看日志：docker compose logs -f app")
    sys.exit(2)
updated = s.get("updated_at") or 0
if updated:
    mins = int((time.time() - updated) // 60)
    refresh = int(os.environ.get("REFRESH_MINUTES") or 45)
    if mins <= refresh * 2 + 10:
        print(f"✅ 最近刷新：{mins} 分钟前")
    else:
        print(f"⚠️  最近刷新：{mins} 分钟前，已超过拉新间隔（{refresh} 分钟）的两倍多，可能挖矿卡住，看日志：docker compose logs -f app")
else:
    print("⚠️  还没有刷新记录：第一次挖家宽需要几分钟，等一会儿再验收。")
countries = s.get("countries") or {}
if not countries:
    print("⚠️  还没有任何国家数据：第一次挖矿未完成，或本轮没挖到合格网关。")
for cc, v in countries.items():
    ver = v.get("verification") or {}
    gateways = len(v.get("gateways") or [])
    if ver.get("ok"):
        print("✅ %s 在线：出口 %s，住宅=%s，线路 %d 条" % (cc, ver.get("exit_ip"), ver.get("is_residential"), gateways))
    else:
        print(f"⚠️  {cc} 待验证/无可用线路（候选 {gateways} 条）：志愿者线路波动属正常，等下一轮拉新。")
'
  [ $? -ne 0 ] && FAIL=1
fi

# ---------- 订阅节点数（不打印 token 和链接） ----------
echo
echo "== 订阅节点 =="
if [ "$HAS_TOKEN" != "1" ]; then
  warn "config 里没有订阅 token，跳过订阅检查（装完后会有）。"
else
  SUB_PATH="$(python3 -c 'import json; print("/sub/" + json.load(open("data/config.json"))["sub_token"])' 2>/dev/null)"
  SUB_B64="$(fetch "$SUB_PATH" || true)"
  unset SUB_PATH
  if [ -z "$SUB_B64" ]; then
    bad "订阅接口没返回内容。网站健康但订阅不通时，看日志：docker compose logs -f app"
  else
    NODES="$(printf '%s' "$SUB_B64" | python3 -c '
import base64, sys
raw = sys.stdin.read().strip()
try:
    text = base64.b64decode(raw).decode("utf-8", "ignore")
except Exception:
    text = raw
print(len([l for l in text.splitlines() if l.strip()]))
')"
    if [ "${NODES:-0}" -gt 0 ] 2>/dev/null; then
      ok "订阅里有 $NODES 个节点（已探活剔除死线）。"
    else
      warn "订阅里暂时 0 个节点：第一次挖矿要等几分钟；装完超过 15 分钟还为 0，看日志 docker compose logs -f app，或在网站点「立即拉新换血」。"
    fi
  fi
fi

echo
if [ "$FAIL" = 0 ]; then
  echo "== 验收通过（警告项属波动/等待时可忽略）=="
else
  echo "== 验收有失败项，按上面 ❌ 的提示处理后重跑 bash scripts/verify.sh =="
fi
exit "$FAIL"
