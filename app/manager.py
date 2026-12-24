#!/usr/bin/env python3
"""Jiakuanyun manager: discover volunteer residential exits, generate Mihomo
configuration, serve the dashboard and fixed subscriptions.

Only Python's standard library plus segno (QR codes) is used.  Secrets live in /data/config.json,
which is created by install.sh and is never part of the public repository.
"""
import base64
import csv
import hashlib
import hmac
import html
import io
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import threading
from concurrent.futures import ThreadPoolExecutor
import time
import urllib.error
import urllib.parse
import urllib.request
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DATA = Path(os.environ.get("DATA_DIR", "/data"))
CONFIG_PATH = DATA / "config.json"
STATE_PATH = DATA / "state.json"
VERIFY_CACHE_PATH = DATA / "verify-cache.json"
MIHOMO_PATH = DATA / "mihomo.yaml"
CANDIDATE_PATH = DATA / "mihomo.candidate.yaml"
VPN_GATE_URL = "https://www.vpngate.net/api/iphone/"
COUNTRY_NAMES = {
    "JP": "日本", "KR": "韩国", "US": "美国", "TW": "台湾", "HK": "香港",
    "SG": "新加坡", "TH": "泰国", "VN": "越南", "CA": "加拿大", "GB": "英国",
    "DE": "德国", "AU": "澳大利亚", "RU": "俄罗斯", "UA": "乌克兰",
    "AR": "阿根廷", "MX": "墨西哥", "BR": "巴西", "IN": "印度",
    "ID": "印度尼西亚", "MY": "马来西亚", "PH": "菲律宾", "NL": "荷兰",
    "FR": "法国", "IT": "意大利", "ES": "西班牙", "PL": "波兰",
    "TR": "土耳其", "AE": "阿联酋", "EC": "厄瓜多尔", "HU": "匈牙利",
    "LV": "拉脱维亚", "GE": "格鲁吉亚", "NZ": "新西兰",
    "PA": "巴拿马", "HR": "克罗地亚", "CL": "智利", "CO": "哥伦比亚",
    "PE": "秘鲁", "UY": "乌拉圭", "PY": "巴拉圭", "BO": "玻利维亚",
    "CR": "哥斯达黎加", "GT": "危地马拉", "DO": "多米尼加", "SE": "瑞典",
    "NO": "挪威", "FI": "芬兰", "DK": "丹麦", "CH": "瑞士", "AT": "奥地利",
    "BE": "比利时", "PT": "葡萄牙", "CZ": "捷克", "SK": "斯洛伐克",
    "RO": "罗马尼亚", "BG": "保加利亚", "GR": "希腊", "RS": "塞尔维亚",
    "SI": "斯洛文尼亚", "EE": "爱沙尼亚", "LT": "立陶宛", "IL": "以色列",
    "EG": "埃及", "ZA": "南非", "NG": "尼日利亚", "KE": "肯尼亚",
    "MA": "摩洛哥", "DZ": "阿尔及利亚", "TN": "突尼斯", "PK": "巴基斯坦",
    "BD": "孟加拉国", "LK": "斯里兰卡", "NP": "尼泊尔", "KH": "柬埔寨",
    "MM": "缅甸", "LA": "老挝", "MN": "蒙古", "KZ": "哈萨克斯坦",
    "UZ": "乌兹别克斯坦", "AM": "亚美尼亚", "AZ": "阿塞拜疆", "MD": "摩尔多瓦",
    "AL": "阿尔巴尼亚", "MK": "北马其顿", "BA": "波黑", "ME": "黑山",
    "IS": "冰岛", "IE": "爱尔兰", "LU": "卢森堡", "MT": "马耳他", "CY": "塞浦路斯",
    "BY": "白俄罗斯", "KG": "吉尔吉斯斯坦", "TJ": "塔吉克斯坦", "TM": "土库曼斯坦",
    "IQ": "伊拉克", "IR": "伊朗", "SA": "沙特阿拉伯", "QA": "卡塔尔",
    "KW": "科威特", "OM": "阿曼", "JO": "约旦", "LB": "黎巴嫩",
    "VE": "委内瑞拉", "CU": "古巴", "JM": "牙买加", "PR": "波多黎各",
    "FJ": "斐济", "PG": "巴布亚新几内亚",
}


def flag(cc):
    return "".join(chr(127397 + ord(c)) for c in cc) if len(cc) == 2 else ""


FLAG = {cc: flag(cc) for cc in COUNTRY_NAMES}
refresh_lock = threading.Lock()


def load_json(path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def save_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp-{secrets.token_hex(4)}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(json.dumps(value, ensure_ascii=False, indent=2))
    tmp.replace(path)


_config_lock = threading.Lock()


def update_config(mutator):
    """Read-modify-write config.json under a lock, merging only the
    fields the mutator touches, so a concurrent install.sh re-run is
    not clobbered by a refresh that loaded config minutes ago."""
    with _config_lock:
        fresh = load_json(CONFIG_PATH, {})
        if not isinstance(fresh, dict):
            fresh = {}
        mutator(fresh)
        save_json(CONFIG_PATH, fresh)
        return fresh


def _as_int(value, default, lo=None, hi=None):
    try:
        value = int(value)
    except (TypeError, ValueError):
        return default
    if lo is not None:
        value = max(lo, value)
    if hi is not None:
        value = min(hi, value)
    return value


def cfg():
    c = load_json(CONFIG_PATH, {})
    if not isinstance(c, dict):
        c = {}
    # Secrets must come from install.sh. Missing/known-default values
    # mean config is lost or corrupt: refuse to serve a guessable
    # subscription instead of silently falling back to change-me.
    if (not c.get("sub_token") or c.get("sub_token") == "change-me"
            or not c.get("uuid") or c.get("uuid") == "00000000-0000-4000-8000-000000000000"
            or not c.get("controller_secret") or c.get("controller_secret") == "change-me"):
        raise RuntimeError(
            "config.json missing or corrupt (no valid uuid/sub_token/"
            "controller_secret). Re-run install.sh to repair; your old "
            "subscription stays invalid until then.")
    c.setdefault("public_host", "127.0.0.1")
    if c.get("public_scheme") not in ("http", "https"):
        c["public_scheme"] = "http"
    c["public_port"] = _as_int(c.get("public_port"), 80, 1, 65535)
    countries = c.get("countries")
    if not isinstance(countries, list) or not countries:
        countries = ["JP", "KR", "US", "TH", "VN"]
    seen = []
    for cc in countries:
        cc = str(cc).strip().upper()
        if len(cc) == 2 and cc.isalpha() and cc not in seen:
            seen.append(cc)
    c["countries"] = seen[:15] or ["JP", "KR", "US", "TH", "VN"]
    c["per_country"] = _as_int(c.get("per_country"), 6, 1, 6)
    c["refresh_minutes"] = _as_int(c.get("refresh_minutes"), 45, 5, 10080)
    # Only mine countries the user picked. Auto-discovery of every
    # country in the volunteer list (up to 40) overwhelmed 1C1G boxes
    # and flooded subscriptions with countries nobody asked for.
    c.setdefault("auto_discover_countries", False)
    c["max_countries"] = _as_int(c.get("max_countries"), 12, 1, 40)
    # Pool A verification cache: a gateway that already verified OK is
    # not re-dialled every round (only new/unverified candidates are),
    # until its result ages out and it gets a spot re-check. Failed
    # gateways cool down briefly instead of dragging every round.
    c["verify_cache_hours"] = _as_int(c.get("verify_cache_hours"), 1, 1, 168)
    c["verify_fail_cooldown_minutes"] = _as_int(
        c.get("verify_fail_cooldown_minutes"), 45, 1, 10080)
    c["verify_cache_keep_days"] = _as_int(c.get("verify_cache_keep_days"), 7, 1, 90)
    c["verify_concurrency"] = _as_int(c.get("verify_concurrency"), 12, 1, 64)
    c["verify_timeout_seconds"] = _as_int(c.get("verify_timeout_seconds"), 10, 3, 60)
    c["probe_cache_seconds"] = _as_int(c.get("probe_cache_seconds"), 120, 30, 3600)
    c.setdefault("admin_password_hash", "")
    # Session version: bumped when the admin password changes so old
    # cookies stop working.
    c["session_version"] = _as_int(c.get("session_version"), 1, 1)
    # Pool B (Cloudflare borrowed exit) is opt-in: pool_mode "ab" enables
    # it, "a" (default) runs pool A only. Old configs without pool_mode
    # keep their previous behaviour: CF credentials present = enabled.
    # Credentials stay in config.json only.
    for key in ("cf_account_id", "cf_api_token", "cf_pages_project",
                "cf_pages_host", "cf_proxyip"):
        if not isinstance(c.get(key), str):
            c[key] = ""
    c["cf_deployed_at"] = _as_int(c.get("cf_deployed_at"), 0, 0)
    c["cf_blocked_at"] = _as_int(c.get("cf_blocked_at"), 0, 0)
    # Low-risk deploy discipline (deploy once, change rarely): editing
    # variables and redeploying is the action Cloudflare's abuse system
    # has been observed to block, so redeploys are throttled and any
    # refusal stops further attempts for a cooldown period.
    c["cf_redeploy_min_hours"] = _as_int(c.get("cf_redeploy_min_hours"), 24, 0, 720)
    c["cf_block_cooldown_days"] = _as_int(c.get("cf_block_cooldown_days"), 7, 0, 90)
    if c.get("pool_mode") not in ("a", "ab"):
        c["pool_mode"] = "ab" if (c["cf_account_id"] and c["cf_api_token"]) else "a"
    return c


def pool_b_enabled(config):
    return config.get("pool_mode") == "ab"


def http_get(url, timeout=30, headers=None):
    req = urllib.request.Request(url, headers={"User-Agent": "jiakuanyun/1.0", **(headers or {})})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def parse_ovpn(text):
    blocks = {}
    for tag in ("ca", "cert", "key", "tls-auth", "tls-crypt", "tls-crypt-v2"):
        m = re.search(rf"<{tag}>\s*(.*?)\s*</{tag}>", text, re.S | re.I)
        if m:
            blocks[tag] = m.group(1).strip() + "\n"
    opts = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line[0] in "#;":
            continue
        parts = line.split()
        if parts:
            opts.setdefault(parts[0].lower(), []).append(parts[1:])
    remote = (opts.get("remote") or [[None, "1194"]])[0]
    proto = ((opts.get("proto") or [["udp"]])[0][0]).lower()
    proto = "tcp" if proto.startswith("tcp") else "udp"
    cipher = (opts.get("cipher") or [[None]])[0][0]
    data_ciphers = (opts.get("data-ciphers") or [[None]])[0][0]
    auth = (opts.get("auth") or [[None]])[0][0]
    comp = (opts.get("comp-lzo") or [[None]])[0]
    key_direction = (opts.get("key-direction") or [[None]])[0][0]
    return {
        "server": remote[0], "port": int(remote[1]) if len(remote) > 1 else 1194,
        "proto": proto, "cipher": cipher,
        "data_ciphers": [x for x in (data_ciphers or "").split(":") if x],
        "auth": auth, "comp_lzo": comp[0] if comp else None,
        "key_direction": int(key_direction) if key_direction and key_direction.isdigit() else None,
        "blocks": blocks,
    }


def fetch_gateways():
    raw = http_get(VPN_GATE_URL, timeout=45).decode("utf-8", "ignore")
    lines = []
    for line in raw.splitlines():
        if not line or line.startswith("*"):
            continue
        lines.append(line[1:] if line.startswith("#") else line)
    rows = list(csv.DictReader(io.StringIO("\n".join(lines))))
    if len(rows) < 5:
        raise RuntimeError(f"VPN Gate returned only {len(rows)} rows")
    return rows


def safe_num(value, default=0):
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def gateway_rank(row):
    def num(key):
        try:
            return float(row.get(key) or 0)
        except ValueError:
            return 0
    score = num("Score")
    ping = num("Ping") or 999
    speed = num("Speed")
    sessions = num("NumVpnSessions")
    operator = (row.get("Operator") or "").lower()
    penalty = 1.0
    if any(x in operator for x in ("academic", "university", "college", "school")):
        penalty *= 0.25
    if sessions > 80:
        penalty *= 0.55
    elif sessions > 40:
        penalty *= 0.8
    return (score * penalty) + min(speed / 1000, 500000) - ping * 3000


def select_gateways(rows, countries, per_country):
    selected = {}
    for cc in countries:
        candidates = [r for r in rows if (r.get("CountryShort") or "").upper() == cc]
        candidates.sort(key=gateway_rank, reverse=True)
        picked, subnets, seen = [], set(), set()
        # First pass: one per /24 for diversity. Second pass fills if needed.
        for diversity in (True, False):
            for row in candidates:
                if row in picked:
                    continue
                subnet = ".".join((row.get("IP") or "").split(".")[:3])
                if diversity and subnet in subnets:
                    continue
                try:
                    ovpn = parse_ovpn(base64.b64decode(row["OpenVPN_ConfigData_Base64"]).decode("utf-8", "ignore"))
                except Exception:
                    continue
                if not ovpn["server"] or "ca" not in ovpn["blocks"]:
                    continue
                identity = (row.get("IP"), ovpn["server"], ovpn["port"], ovpn["proto"])
                if identity in seen:
                    continue
                seen.add(identity)
                item = dict(row)
                item["_ovpn"] = ovpn
                picked.append(item)
                subnets.add(subnet)
                if len(picked) >= per_country:
                    break
            if len(picked) >= per_country:
                break
        selected[cc] = picked
    return selected


def build_mihomo(selected, config, countries=None):
    proxies, groups, listeners, meta = [], [], [], {}
    for idx, cc in enumerate(countries or config["countries"]):
        names = []
        country_meta = []
        for n, row in enumerate(selected.get(cc, []), 1):
            ovpn = row["_ovpn"]
            name = f"{cc}-{n}-{row.get('IP')}"
            proxy = {
                "name": name, "type": "openvpn", "server": ovpn["server"],
                "port": ovpn["port"], "proto": ovpn["proto"], "udp": True,
                "username": "vpn", "password": "vpn",
                "ca": ovpn["blocks"]["ca"], "remote-dns-resolve": True,
                "dns": ["1.1.1.1", "8.8.8.8"], "handshake-timeout": 25,
                "ping": 10, "ping-restart": 60,
            }
            if "cert" in ovpn["blocks"] and "key" in ovpn["blocks"]:
                proxy["cert"] = ovpn["blocks"]["cert"]
                proxy["key"] = ovpn["blocks"]["key"]
            for tag in ("tls-auth", "tls-crypt", "tls-crypt-v2"):
                if tag in ovpn["blocks"]:
                    proxy[tag] = ovpn["blocks"][tag]
                    break
            if ovpn["cipher"]:
                proxy["cipher"] = ovpn["cipher"]
            if ovpn["data_ciphers"]:
                proxy["data-ciphers"] = ovpn["data_ciphers"]
            if ovpn["auth"]:
                proxy["auth"] = ovpn["auth"]
            if ovpn["comp_lzo"] in ("yes", "no", "adaptive"):
                proxy["comp-lzo"] = ovpn["comp_lzo"]
            if ovpn["key_direction"] is not None:
                proxy["key-direction"] = ovpn["key_direction"]
            proxies.append(proxy)
            names.append(name)
            country_meta.append({
                "name": name, "ip": row.get("IP"), "operator": row.get("Operator") or "",
                "score": int(safe_num(row.get("Score"))),
                "ping_ms": int(safe_num(row.get("Ping"))),
                "speed_mbps": round(safe_num(row.get("Speed")) / 1_000_000, 1),
                "sessions": int(safe_num(row.get("NumVpnSessions"))),
            })
        group = f"HOME-{cc}"
        if names:
            groups.append({
                "name": group, "type": "fallback", "proxies": names,
                "url": "https://www.gstatic.com/generate_204", "interval": 10,
            })
        else:
            groups.append({"name": group, "type": "select", "proxies": ["DIRECT"]})
        listeners.append({
            "name": f"in-{cc.lower()}", "type": "vless", "listen": "0.0.0.0",
            "port": 21000 + idx, "proxy": group, "ws-path": f"/ws/{cc.lower()}",
            "allow-insecure": True,
            "users": [{"username": cc.lower(), "uuid": config["uuid"]}],
        })
        listeners.append({
            "name": f"verify-{cc.lower()}", "type": "socks", "listen": "0.0.0.0",
            "port": 22000 + idx, "proxy": group, "udp": True,
            "users": [{"username": "verify", "password": config["controller_secret"]}],
        })
        for n, name in enumerate(names):
            listeners.append({
                "name": f"verify-{cc.lower()}-{n+1}", "type": "socks", "listen": "0.0.0.0",
                "port": 23000 + idx * 10 + n, "proxy": name, "udp": True,
                "users": [{"username": "verify", "password": config["controller_secret"]}],
            })
        # Expose up to six distinct verified exits per country as separate
        # nodes; each extra node is a fallback group rotated to start at
        # that exit, so a dead first line does not take the others down.
        for k in range(2, min(len(names), 6) + 1):
            groupk = f"HOME-{cc}{k}"
            groups.append({
                "name": groupk, "type": "fallback",
                "proxies": names[k - 1:] + names[:k - 1],
                "url": "https://www.gstatic.com/generate_204", "interval": 10,
            })
            listeners.append({
                "name": f"in-{cc.lower()}{k}", "type": "vless", "listen": "0.0.0.0",
                "port": 24000 + idx * 8 + (k - 2), "proxy": groupk,
                "ws-path": f"/ws/{cc.lower()}{k}",
                "allow-insecure": True,
                "users": [{"username": cc.lower() + str(k), "uuid": config["uuid"]}],
            })
        meta[cc] = country_meta
    doc = {
        "mixed-port": 7890, "allow-lan": False, "mode": "rule", "log-level": "warning",
        "ipv6": False, "external-controller": "0.0.0.0:9090",
        "secret": config["controller_secret"],
        "dns": {"enable": True, "ipv6": False, "enhanced-mode": "fake-ip",
                "nameserver": ["1.1.1.1", "8.8.8.8"]},
        "proxies": proxies, "proxy-groups": groups, "listeners": listeners,
        "rules": ["MATCH,DIRECT"],
    }
    return doc, meta


def controller(path, method="GET", payload=None, timeout=15):
    config = cfg()
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        "http://core:9090" + path, data=data, method=method,
        headers={"Authorization": "Bearer " + config["controller_secret"],
                 "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        body = r.read()
        return json.loads(body) if body else {}


class CurlTimeout(RuntimeError):
    """The tunnel/query timed out (as opposed to answering badly)."""


def curl_via_socks(port, url, timeout=25):
    config = cfg()
    auth = urllib.parse.quote("verify") + ":" + urllib.parse.quote(config["controller_secret"])
    cmd = ["curl", "-fsSL", "--max-time", str(timeout),
           "--socks5-hostname", f"{auth}@core:{port}", url]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 5)
    except subprocess.TimeoutExpired:
        raise CurlTimeout(f"curl timed out after {timeout}s")
    if out.returncode != 0:
        err = (out.stderr or "curl failed").strip()[-300:]
        # curl exit 28 is --max-time expiry; a pure timeout means the
        # volunteer tunnel never came up, so retrying rarely helps.
        if out.returncode == 28 or "timed out" in err.lower():
            raise CurlTimeout(err)
        raise RuntimeError(err)
    return out.stdout


def verify_country(cc, index, port=None):
    """End-to-end check of one candidate line through its socks port.

    ipinfo (exit IP/country) and ippure (residential/fraud) are queried
    in parallel: neither result is needed to ask the other, and serial
    queries doubled the wait on slow volunteer tunnels.
    """
    config = cfg()
    timeout = max(3, int(config.get("verify_timeout_seconds") or 10))
    result = {"ok": False, "checked_at": int(time.time())}
    if not port:
        # Group check (kept for compatibility; refresh no longer needs
        # a separate group round, see refresh()).
        try:
            delay = controller(
                f"/group/HOME-{cc}/delay?url=" +
                urllib.parse.quote("https://www.gstatic.com/generate_204", safe="") +
                "&timeout=15000", timeout=20)
            result["delay_ms"] = delay.get("delay")
        except Exception as e:
            result["delay_error"] = str(e)[:200]
    socks_port = port or (22000 + index)
    def query(url):
        return json.loads(curl_via_socks(socks_port, url, timeout))
    with ThreadPoolExecutor(max_workers=2) as pool:
        info_future = pool.submit(query, "https://ipinfo.io/json")
        pure_future = pool.submit(query, "https://my.ippure.com/v1/info")
        try:
            info = info_future.result()
            result.update({"exit_ip": info.get("ip"), "exit_country": info.get("country"),
                           "org": info.get("org"), "city": info.get("city")})
        except CurlTimeout as e:
            result["exit_error"] = str(e)[:200]
            result["timed_out"] = True
        except Exception as e:
            result["exit_error"] = str(e)[:200]
        try:
            pure = pure_future.result()
            result.update({"is_residential": pure.get("isResidential"),
                           "fraud_score": pure.get("fraudScore"),
                           "ippure_ip": pure.get("ip")})
        except Exception as e:
            result["ippure_error"] = str(e)[:200]
    result["ok"] = bool(result.get("exit_ip") and result.get("exit_country") == cc)
    return result


# ---- Pool A verification cache -------------------------------------------
# Re-dialling every candidate every round was the slow part of refresh:
# hundreds of volunteer tunnels, most of them already known good or
# known dead. Results are cached per gateway; each round only dials
# candidates that have never been verified, whose OK result aged out
# (spot re-check, so a silently dead line does not stay "online"), or
# whose failure cooldown expired.
def gateway_key(cc, row):
    ovpn = row.get("_ovpn") or {}
    return "|".join(str(x) for x in (
        cc, row.get("IP") or "", ovpn.get("server") or "",
        ovpn.get("port") or "", ovpn.get("proto") or ""))


def load_verify_cache():
    cache = load_json(VERIFY_CACHE_PATH, {})
    return cache if isinstance(cache, dict) else {}


def cached_verification(cache, key, config, now):
    """Return (verification, kind) on a usable cache hit, else (None, why).

    kind is "ok" for a still-fresh verified line, "fail_cooldown" for a
    recently failed line that should not be retried yet.
    """
    entry = cache.get(key)
    if not isinstance(entry, dict):
        return None, "new"
    checked = _as_int(entry.get("checked_at"), 0, 0)
    if not checked or checked > now + 300:
        return None, "new"
    age = now - checked
    if entry.get("ok"):
        if age < int(config.get("verify_cache_hours") or 1) * 3600:
            return {**entry, "cached": True}, "ok"
        return None, "expired_ok"
    if age < int(config.get("verify_fail_cooldown_minutes") or 45) * 60:
        return {**entry, "cached": True}, "fail_cooldown"
    return None, "expired_fail"


def prune_verify_cache(cache, config, now):
    keep = _as_int(config.get("verify_cache_keep_days"), 7, 1) * 86400
    return {k: v for k, v in cache.items()
            if isinstance(v, dict)
            and 0 < _as_int(v.get("checked_at"), 0, 0) <= now + 300
            and now - _as_int(v.get("checked_at"), 0, 0) < keep}


def caddy_text(config, countries):
    routes = []
    for idx, cc in enumerate(countries):
        routes.append(f"""    @ws_{cc.lower()} path /ws/{cc.lower()} /ws/{cc.lower()}/*
    handle @ws_{cc.lower()} {{
        reverse_proxy core:{21000 + idx}
    }}""")
        for k in range(2, 7):
            routes.append(f"""    @ws_{cc.lower()}{k} path /ws/{cc.lower()}{k} /ws/{cc.lower()}{k}/*
    handle @ws_{cc.lower()}{k} {{
        reverse_proxy core:{24000 + idx * 8 + (k - 2)}
    }}""")
    site = config.get("caddy_site") or ":8080"
    # Behind an SNI-passthrough front door (nginx stream ssl_preread)
    # Caddy terminates TLS itself on 18443 and ACME cannot reach it,
    # so the user drops a manually issued cert into data/certs/. When
    # present, reference it here; sync_caddy rewrites this file every
    # refresh, so a hand-edited tls line would be lost. Paths are as
    # seen inside the web container (./data mounted at /srv-data).
    tls_line = ""
    if not site.startswith(":"):
        certs = DATA / "certs"
        if (certs / "home.crt").exists() and (certs / "home.key").exists():
            tls_line = "    tls /srv-data/certs/home.crt /srv-data/certs/home.key\n"
    body = tls_line + "\n".join(routes) + """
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
    # Compose maps host 80->8080 and 443->8443, so Caddy must listen
    # on 8080/8443 inside the container in BOTH modes. Without these
    # globals a domain site listens on container 80/443, which nothing
    # forwards to: site unreachable and ACME never completes.
    # The admin endpoint is only reachable inside the Compose network;
    # it is never published on the host.
    return ("{\n    admin 0.0.0.0:2019\n    http_port 8080\n"
            "    https_port 8443\n}\n" + site + " {\n" + body + "}\n")


def sync_caddy(config, countries):
    """Keep web routing in step with the mined countries and node count."""
    text = caddy_text(config, countries)
    try:
        tmp = DATA / f"Caddyfile.tmp-{secrets.token_hex(4)}"
        tmp.write_text(text, encoding="utf-8")
        tmp.replace(DATA / "Caddyfile")
    except Exception as e:
        print("caddyfile write failed:", e, flush=True)
    try:
        req = urllib.request.Request(
            "http://web:2019/load", data=text.encode(), method="POST",
            headers={"Content-Type": "text/caddyfile"})
        with urllib.request.urlopen(req, timeout=15) as r:
            r.read()
    except Exception as e:
        print("caddy reload deferred:", e, flush=True)


# ---- Pool B: Cloudflare borrowed exit -------------------------------------
# Public landing-pool domains resolve to many candidate hosts. Most are
# datacenter machines; residential exits are screened out by checking the
# ASN/hosting flags and then dialing through the candidate to a
# Cloudflare-fronted trace endpoint, which reports the real exit.
CF_POOL_DOMAINS = {
    "HK": "ProxyIP.HK.CMLiussss.net", "SG": "ProxyIP.SG.CMLiussss.net",
    "JP": "ProxyIP.JP.CMLiussss.net", "KR": "ProxyIP.KR.CMLiussss.net",
    "TW": "ProxyIP.TW.CMLiussss.net", "US": "ProxyIP.US.CMLiussss.net",
    "CA": "ProxyIP.CA.CMLiussss.net", "GB": "ProxyIP.GB.CMLiussss.net",
    "DE": "ProxyIP.DE.CMLiussss.net", "FR": "ProxyIP.FR.CMLiussss.net",
    "NL": "ProxyIP.NL.CMLiussss.net", "SE": "ProxyIP.SE.CMLiussss.net",
    "RU": "ProxyIP.RU.CMLiussss.net", "LV": "ProxyIP.LV.CMLiussss.net",
    "IN": "ProxyIP.IN.CMLiussss.net",
}
CF_TRACE_HOST = "www.cloudflare.com"


def cf_resolve(domain):
    try:
        url = "https://dns.google/resolve?" + urllib.parse.urlencode(
            {"name": domain, "type": "A"})
        req = urllib.request.Request(url, headers={"User-Agent": "jiakuanyun/1.0"})
        with urllib.request.urlopen(req, timeout=15) as resp:
            data = json.loads(resp.read().decode())
        return [a["data"] for a in data.get("Answer", []) if a.get("type") == 1]
    except Exception:
        try:
            return sorted({x[4][0] for x in socket.getaddrinfo(domain, 443, socket.AF_INET)})
        except Exception:
            return []


def cf_screen(ips):
    """Batch-check hosting flags; keep non-hosting candidates only."""
    kept = {}
    for i in range(0, len(ips), 100):
        batch = ips[i:i + 100]
        try:
            body = json.dumps([{"query": ip, "fields":
                                "status,query,countryCode,isp,org,as,hosting,proxy,mobile"}
                               for ip in batch]).encode()
            req = urllib.request.Request(
                "http://ip-api.com/batch", data=body,
                headers={"Content-Type": "application/json", "User-Agent": "jiakuanyun/1.0"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                rows = json.loads(resp.read().decode())
        except Exception:
            continue
        for row in rows:
            if (row.get("status") == "success" and row.get("hosting") is False
                    and row.get("proxy") is not True):
                kept[row["query"]] = row
    return kept


def cf_trace_verify(ip):
    """Dial through the candidate; the trace endpoint reports the exit."""
    started = time.time()
    try:
        out = subprocess.run(
            ["curl", "-s", "--noproxy", "*", "--max-time", "12",
             "--resolve", f"{CF_TRACE_HOST}:443:{ip}",
             f"https://{CF_TRACE_HOST}/cdn-cgi/trace"],
            capture_output=True, text=True, timeout=20)
        fields = dict(line.split("=", 1) for line in out.stdout.splitlines() if "=" in line)
        if fields.get("ip") and fields.get("loc"):
            return {"exit_ip": fields["ip"], "exit_country": fields["loc"],
                    "delay_ms": int((time.time() - started) * 1000)}
    except Exception:
        pass
    return None


def cf_mine(config):
    """Mine pool B: resolve, screen, dial-verify. Returns verified nodes."""
    if not pool_b_enabled(config):
        return {"updated_at": int(time.time()), "candidates": 0,
                "screened": 0, "verified": 0, "nodes": []}
    candidates = {}
    # Resolve all pool domains in parallel; serial DNS lookups were a
    # visible slice of every refresh round.
    with ThreadPoolExecutor(max_workers=len(CF_POOL_DOMAINS)) as pool:
        resolved = pool.map(lambda item: (item[0], cf_resolve(item[1])),
                            CF_POOL_DOMAINS.items())
        for cc, ips in resolved:
            for ip in ips[:60]:
                candidates.setdefault(ip, cc)
    screened = cf_screen(sorted(candidates))
    nodes = []
    ordered = sorted(screened.items(), key=lambda kv: bool(kv[1].get("proxy")))
    def check(item):
        ip, info = item
        ver = cf_trace_verify(ip)
        if not ver:
            return None
        return {"proxyip": ip, "expected_country": candidates.get(ip),
                "exit_ip": ver["exit_ip"], "exit_country": ver["exit_country"],
                "org": info.get("org") or info.get("isp") or "",
                "asn": info.get("as") or "", "hosting": False,
                "proxy_flag": bool(info.get("proxy")),
                "delay_ms": ver["delay_ms"], "checked_at": int(time.time())}
    with ThreadPoolExecutor(max_workers=12) as pool:
        for node in pool.map(check, ordered[:80]):
            if node:
                nodes.append(node)
    consumer = ("telecom", "broadband", "netvigator", "hkt", "pccw", "comcast",
                "verizon", "spectrum", "rogers", "bell", "telus", "kddi",
                "softbank", "broadnnet", "hinet", "chunghwa", "singtel",
                "starhub", "virgin", "vodafone", "orange", "telefonica",
                "cable", "fiber", "fibre", "dsl", "communications")
    def score(node):
        org = (node.get("org") or "").lower()
        value = 0
        if any(k in org for k in consumer):
            value += 100
        if node["exit_ip"] == node["proxyip"]:
            value += 20
        if node["proxy_flag"]:
            value -= 50
        return value
    for node in nodes:
        node["score"] = score(node)
    nodes.sort(key=lambda n: (-n["score"], n["delay_ms"]))
    # Keep the best few exits per country (not just one): the dashboard
    # groups pool B by country, and a wider list also makes the
    # "current landing still alive" check in cf_sync less flaky.
    # Only the single published landing enters the subscription.
    by_country = {}
    for node in nodes:
        bucket = by_country.setdefault(node["exit_country"], [])
        if len(bucket) < 3:
            bucket.append(node)
    kept = [node for bucket in by_country.values() for node in bucket]
    kept.sort(key=lambda n: (-n["score"], n["delay_ms"]))
    return {"updated_at": int(time.time()), "candidates": len(candidates),
            "screened": len(screened), "verified": len(nodes),
            "nodes": kept}


class CfApiError(RuntimeError):
    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


def cf_api(config, method, path, payload=None, raw=None, content_type=None):
    url = "https://api.cloudflare.com/client/v4" + path
    headers = {"Authorization": "Bearer " + config["cf_api_token"]}
    data = raw
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            body = json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        try:
            body = json.loads(e.read().decode())
        except Exception:
            body = {}
        raise CfApiError(f"HTTP {e.code}: {body.get('errors') or 'request failed'}",
                         status=e.code)
    if body.get("success") is False:
        raise CfApiError(f"api refused: {body.get('errors')}")
    return body


def _cf_pages_env(config, proxyip):
    return {"UUID": {"type": "plain_text", "value": config["uuid"]},
            "PROXYIP": {"type": "plain_text", "value": proxyip},
            "JIAKUANYUN": {"type": "plain_text", "value": "1"}}


def cf_deploy(config, proxyip):
    """Deploy the pool B front door as a Cloudflare Pages project.

    Pages, not Workers: on fresh accounts the workers.dev channel can be
    silently blocked (every request 1101, even a hello worker) while the
    Pages channel works. Discipline is deploy once, change rarely:
    UUID/PROXYIP are decided before deployment and set in one pass, and
    this is only called when the landing host is dead or nothing is
    deployed yet, subject to the throttle/cooldown in cf_sync. If the
    project already exists with the same env, return its pages.dev host
    without redeploying at all.

    PROXYIP is a bare, dial-verified landing IP, never a pool domain:
    a domain resolves to a rotating pool, so the real exit would be
    unverified and could silently become datacenter or another country.
    """
    account = config["cf_account_id"]
    name = config.get("cf_pages_project") or ""
    if not name:
        # Unique per instance: a fixed "home-relay" collides with the
        # user's own projects and with other jiakuanyun instances
        # sharing one CF account, and deploying would overwrite them.
        name = "home-relay-" + secrets.token_hex(3)
        config["cf_pages_project"] = name
    base = f"/accounts/{account}/pages/projects"
    project = None
    try:
        project = cf_api(config, "GET", f"{base}/{name}").get("result") or {}
    except CfApiError as e:
        if e.status != 404:
            raise
    if project is None:
        env = _cf_pages_env(config, proxyip)
        deployment_config = {"env_vars": env,
                             "compatibility_date": "2025-04-01",
                             "compatibility_flags": ["nodejs_compat"]}
        created = cf_api(config, "POST", base, {
            "name": name, "production_branch": "main",
            "deployment_configs": {"production": deployment_config,
                                   "preview": deployment_config}})
        project = created.get("result") or {}
    else:
        configs = project.get("deployment_configs") or {}
        production = configs.get("production") or {}
        env_vars = production.get("env_vars") or {}
        current = {k: (v or {}).get("value") for k, v in env_vars.items()}
        # Ownership: only take over a project that is ours (marker env
        # or same UUID). A same-named foreign project is never touched.
        if current.get("JIAKUANYUN") != "1" and current.get("UUID") != config["uuid"]:
            raise CfApiError(
                f"Pages project {name} already exists and is not owned "
                "by jiakuanyun; refusing to overwrite it. Change "
                "cf_pages_project in data/config.json or use another "
                "CF account.", status=409)
        if current.get("UUID") == config["uuid"] and current.get("PROXYIP") == proxyip:
            # Env already as wanted. Only skip deployment if a
            # successful production deployment actually exists; a
            # half-finished first deploy must be completed, not
            # reported as online.
            latest = project.get("latest_deployment") or {}
            stage = ((latest.get("latest_stage") or {}).get("status")
                     or latest.get("status") or "")
            if stage == "success":
                return project.get("subdomain") or f"{name}.pages.dev"
        merged = dict(env_vars)
        merged.update(_cf_pages_env(config, proxyip))
        deployment_config = {"env_vars": merged,
                             "compatibility_date": "2025-04-01",
                             "compatibility_flags": ["nodejs_compat"]}
        cf_api(config, "PATCH", f"{base}/{name}", {
            "deployment_configs": {"production": deployment_config,
                                   "preview": deployment_config}})
    worker = (Path(__file__).parent / "cf-worker.js").read_bytes()
    index = b"home-relay\n"
    manifest = {"/index.html": hashlib.md5(index).hexdigest()}
    boundary = "----pages" + secrets.token_hex(8)
    body = b""
    # _worker.js must be its own multipart field (Pages advanced mode);
    # putting it in the manifest serves it as a static file instead.
    for field, filename, ctype, content in (
            ("manifest", None, "application/json", json.dumps(manifest).encode()),
            ("_worker.js", "_worker.js", "application/javascript+module", worker),
            ("/index.html", "index.html", "text/html", index)):
        disp = f'form-data; name="{field}"'
        if filename:
            disp += f'; filename="{filename}"'
        body += (f"--{boundary}\r\nContent-Disposition: {disp}\r\n"
                 f"Content-Type: {ctype}\r\n\r\n").encode() + content + b"\r\n"
    body += f"--{boundary}--\r\n".encode()
    cf_api(config, "POST", f"{base}/{name}/deployments",
           raw=body, content_type=f"multipart/form-data; boundary={boundary}")
    return project.get("subdomain") or f"{name}.pages.dev"


def _cf_front_door_alive(host):
    """Probe the pages.dev front door itself. A deleted project or a
    blocked front door must not stay "alive" just because the landing
    IP still appears in this round's mining list."""
    if not host:
        return False
    try:
        req = urllib.request.Request(
            f"https://{host}/", headers={"User-Agent": "jiakuanyun/1.0"})
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status == 200
    except Exception:
        return False


def _cf_error_is_abuse(exc):
    """Only abuse-style refusals earn the long cooldown. Credential
    mistakes (401/403), ownership conflicts (409), CF 5xx and local
    network failures must not lock pool B for a week."""
    if isinstance(exc, CfApiError):
        if exc.status in (401, 403, 404, 409):
            return False
        if exc.status and exc.status >= 500:
            return False
        text = str(exc).lower()
        return any(k in text for k in
                   ("abuse", "blocked", "1101", "suspended", "restricted"))
    return False


def cf_sync(config, pool_state, old_published=None):
    """Keep the front door pointed at a verified landing host.

    Low-risk rules, in order: a live landing is never changed; without
    credentials nothing is deployed; after an abuse refusal no new
    attempt is made for cf_block_cooldown_days; redeploys are at most
    one per cf_redeploy_min_hours. A temporarily offline pool B node is
    always preferred over risking the Cloudflare account. A mining
    round that finds nothing keeps the previous published node instead
    of yanking it from the subscription.
    """
    if not pool_b_enabled(config):
        return None
    nodes = pool_state.get("nodes") or []
    now = int(time.time())
    current = config.get("cf_proxyip") or ""
    alive = next((n for n in nodes if n["proxyip"] == current), None)
    if not nodes:
        pool_state["deploy_status"] = "no_nodes"
        if old_published and config.get("cf_pages_host"):
            return old_published
        return alive
    if config.get("cf_pages_host") and alive:
        if _cf_front_door_alive(config["cf_pages_host"]):
            pool_state["deploy_status"] = "alive"
            return alive
        pool_state["deploy_status"] = "front_door_down"
        # Front door is gone but landing is fine: fall through to a
        # redeploy of the SAME landing, still throttled below.
    if not (config.get("cf_account_id") and config.get("cf_api_token")):
        pool_state["deploy_status"] = "no_credentials"
        return alive or old_published
    blocked_at = _as_int(config.get("cf_blocked_at"), 0, 0)
    cooldown = _as_int(config.get("cf_block_cooldown_days"), 7, 0) * 86400
    if blocked_at and now - blocked_at < cooldown:
        pool_state["deploy_status"] = "blocked_cooldown"
        pool_state["deploy_retry_after"] = blocked_at + cooldown
        return old_published
    deployed_at = _as_int(config.get("cf_deployed_at"), 0, 0)
    min_interval = _as_int(config.get("cf_redeploy_min_hours"), 24, 0) * 3600
    if deployed_at and now - deployed_at < min_interval:
        pool_state["deploy_status"] = "throttled"
        pool_state["deploy_retry_after"] = deployed_at + min_interval
        return old_published
    # Highest score first (consumer ISP, exit == landing, no proxy flag),
    # lowest delay within that tier: the most stable landing available.
    # If only the front door died, redeploy the same landing.
    if alive and pool_state.get("deploy_status") == "front_door_down":
        best = alive
    else:
        best = max(nodes, key=lambda n: (n.get("score", 0), -n.get("delay_ms", 999999)))
    try:
        host = cf_deploy(config, best["proxyip"])
    except Exception as e:
        if _cf_error_is_abuse(e):
            def mark_blocked(fresh):
                fresh["cf_blocked_at"] = now
            update_config(mark_blocked)
            pool_state["deploy_status"] = "blocked"
            pool_state["deploy_retry_after"] = now + cooldown
            print("cf deploy refused (abuse), cooling down:", e, flush=True)
        else:
            pool_state["deploy_status"] = "deploy_error"
            print("cf deploy failed (no cooldown):", e, flush=True)
        pool_state["deploy_error"] = str(e)[:300]
        return old_published
    def mark_deployed(fresh):
        fresh["cf_pages_host"] = host
        fresh["cf_proxyip"] = best["proxyip"]
        fresh["cf_pages_project"] = config.get("cf_pages_project") or fresh.get("cf_pages_project", "")
        fresh["cf_deployed_at"] = now
        fresh["cf_blocked_at"] = 0
    update_config(mark_deployed)
    config["cf_pages_host"] = host
    config["cf_proxyip"] = best["proxyip"]
    pool_state["deploy_status"] = "deployed"
    return best


class _PoolBDisabled(Exception):
    pass


def refresh(reason="scheduled"):
    if not refresh_lock.acquire(blocking=False):
        return {"ok": False, "error": "refresh already running"}
    started = int(time.time())
    phases = {}
    previous_doc = None
    publish_fn = None
    def mark(name, since):
        phases[name] = round(time.time() - since, 1)
        return time.time()
    try:
        phase_t = time.time()
        config = cfg()
        rows = fetch_gateways()
        # Default: only the countries the user picked. Auto-discovery
        # (opt-in, capped) adds other countries from the volunteer
        # list; mining up to 40 countries overwhelmed 1C1G boxes.
        countries = list(config["countries"])
        if config.get("auto_discover_countries"):
            counts = {}
            for row in rows:
                cc = (row.get("CountryShort") or "").strip().upper()
                if len(cc) == 2:
                    counts[cc] = counts.get(cc, 0) + 1
            extras = sorted((cc for cc in counts if cc not in countries),
                            key=lambda cc: -counts[cc])
            countries = (countries + extras)[:config["max_countries"]]
        selected = select_gateways(rows, countries, min(10, int(config["per_country"]) * 2 + 2))
        doc, meta = build_mihomo(selected, config, countries)
        if not doc["proxies"]:
            raise RuntimeError("no usable gateways selected; keeping previous config")
        phase_t = mark("fetch_select", phase_t)
        def publish(document):
            CANDIDATE_PATH.write_text(json.dumps(document, ensure_ascii=False), encoding="utf-8")
            os.chmod(CANDIDATE_PATH, 0o600)
            test = subprocess.run(
                ["/usr/local/bin/mihomo", "-t", "-d", str(DATA), "-f", str(CANDIDATE_PATH)],
                capture_output=True, text=True, timeout=60)
            if test.returncode != 0:
                raise RuntimeError("mihomo config test failed: " + (test.stdout + test.stderr)[-800:])
            CANDIDATE_PATH.replace(MIHOMO_PATH)
            os.chmod(MIHOMO_PATH, 0o600)
            last_error = None
            for _ in range(15):
                try:
                    controller("/configs?force=true", "PUT", {"path": str(MIHOMO_PATH)}, timeout=30)
                    last_error = None
                    break
                except Exception as e:
                    last_error = e
                    time.sleep(2)
            if last_error:
                print("controller reload deferred:", last_error, flush=True)
            time.sleep(3)

        previous_doc = load_json(MIHOMO_PATH, None)
        publish_fn = publish
        publish(doc)
        phase_t = mark("publish_candidates", phase_t)
        # Phase 2: verify candidates, but only the ones that need it.
        # Already-verified lines reuse the cache; recently failed lines
        # cool down; new/expired candidates are dialled for real.
        verify_started = time.time()
        now = int(time.time())
        cache = load_verify_cache()
        jobs, results = [], {}
        cache_hits = cache_ok = cache_fail = 0
        for idx, cc in enumerate(countries):
            for n, row in enumerate(selected.get(cc, [])):
                key = gateway_key(cc, row)
                hit, kind = cached_verification(cache, key, config, now)
                if hit is not None:
                    results.setdefault(cc, {})[n] = hit
                    cache_hits += 1
                    if kind == "ok":
                        cache_ok += 1
                    else:
                        cache_fail += 1
                else:
                    jobs.append((cc, idx, n, row, key))
        def check(job):
            cc, idx, n, row, key = job
            ver = verify_country(cc, idx, port=23000 + idx * 10 + n)
            if not ver.get("ok") and not ver.get("timed_out"):
                # Connected but answered badly (wrong exit country, one
                # query failed): volunteer tunnels often fail the first
                # TLS handshake while warming up, one retry rescues real
                # lines. A pure timeout means the tunnel never came up;
                # retrying it only drags the round out.
                time.sleep(1)
                retry = verify_country(cc, idx, port=23000 + idx * 10 + n)
                if retry.get("ok") or ver.get("exit_ip") is None:
                    ver = retry
            return cc, n, key, ver
        fresh_ok = fresh_fail = 0
        if jobs:
            workers = config["verify_concurrency"]
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for cc, n, key, ver in pool.map(check, jobs):
                    results.setdefault(cc, {})[n] = ver
                    cache[key] = {**ver, "cc": cc}
                    if ver.get("ok"):
                        fresh_ok += 1
                    else:
                        fresh_fail += 1
        cache = prune_verify_cache(cache, config, int(time.time()))
        try:
            save_json(VERIFY_CACHE_PATH, cache)
        except Exception as e:
            print("verify cache save failed:", e, flush=True)
        total_candidates = sum(len(selected.get(cc, [])) for cc in countries)
        verify_elapsed = time.time() - verify_started
        verify_stats = {"candidates": total_candidates,
                        "cache_hits": cache_hits, "cache_ok": cache_ok,
                        "cache_fail_cooldown": cache_fail,
                        "fresh": len(jobs), "fresh_ok": fresh_ok,
                        "fresh_fail": fresh_fail,
                        "elapsed_seconds": round(verify_elapsed, 1)}
        print(f"verify: candidates={total_candidates} cache_hits={cache_hits} "
              f"(ok={cache_ok} fail_cooldown={cache_fail}) fresh={len(jobs)} "
              f"fresh_ok={fresh_ok} fresh_fail={fresh_fail} "
              f"elapsed={verify_elapsed:.1f}s", flush=True)
        phase_t = mark("verify", phase_t)
        filtered = {}
        for cc in countries:
            ranked = []
            for n, row in enumerate(selected.get(cc, [])):
                ver = (results.get(cc) or {}).get(n, {})
                quality = 0
                if ver.get("ok"): quality += 100
                if ver.get("is_residential") is True: quality += 30
                if ver.get("fraud_score") is not None:
                    quality -= min(safe_num(ver["fraud_score"]), 100)
                row["_verification"] = ver
                ranked.append((quality, row))
            ranked.sort(key=lambda x: x[0], reverse=True)
            # A verified line stays even with a high fraud score; the
            # score only ranks lines. Keeping dead lines ahead of a
            # verified one would break the fallback group.
            good = [row for _, row in ranked if (row.get("_verification") or {}).get("ok")]
            filtered[cc] = (good or [row for _, row in ranked])[:int(config["per_country"])]
        selected = filtered
        doc, meta = build_mihomo(selected, config, countries)
        sync_caddy(config, countries)
        for cc in countries:
            for item, row in zip(meta.get(cc, []), selected.get(cc, [])):
                item["verification"] = row.get("_verification") or {}
        publish(doc)
        phase_t = mark("publish_filtered", phase_t)
        # No separate group verification round: the country's status is
        # assembled from its best candidate result above (preferring a
        # verified non-datacenter exit, matching what the subscription
        # will actually publish). Re-dialling the fallback group here
        # duplicated phase 2 and kept countries "待验证" for minutes.
        country_state = {}
        for cc in countries:
            gateways = meta.get(cc, [])
            vers = [g.get("verification") or {} for g in gateways]
            verification = (
                next((v for v in vers
                      if v.get("ok") and v.get("is_residential") is not False), None)
                or next((v for v in vers if v.get("ok")), None)
                or (vers[0] if vers else
                    {"ok": False, "checked_at": int(time.time()),
                     "error": "no gateway available"}))
            if gateways and not verification.get("ok"):
                verification = {**verification,
                                "error": verification.get("error")
                                or "no verified gateway this round"}
            country_state[cc] = {"name": COUNTRY_NAMES.get(cc, cc), "flag": flag(cc),
                                 "gateways": gateways, "verification": verification}
        state = {"ok": True, "reason": reason, "updated_at": int(time.time()),
                 "started_at": started, "source_rows": len(rows),
                 "verify_stats": verify_stats,
                 "countries_order": countries, "countries": country_state}
        # Pool B mines every round too (pool_mode=ab only); a failure
        # keeps the previous pool.
        try:
            if not pool_b_enabled(config):
                raise _PoolBDisabled
            pool_state = cf_mine(config)
            old_pool = (load_json(STATE_PATH, {}).get("cf_pool") or {})
            published = cf_sync(config, pool_state,
                                old_published=old_pool.get("published"))
            pool_state["published"] = published
            state["cf_pool"] = pool_state
            print("cf pool:", pool_state["candidates"], "candidates,",
                  pool_state["verified"], "verified, published",
                  bool(published and config.get("cf_pages_host")), flush=True)
        except _PoolBDisabled:
            pass  # pool A only: no cf_pool in state, no CF node anywhere
        except Exception as e:
            old = load_json(STATE_PATH, {})
            if old.get("cf_pool"):
                state["cf_pool"] = old["cf_pool"]
            print("cf pool mining failed:", e, flush=True)
        mark("cf_pool", phase_t)
        state["refresh_phases"] = phases
        print(f"refresh done: reason={reason} phases={phases} "
              f"total_elapsed={time.time() - started:.1f}s", flush=True)
        save_json(STATE_PATH, state)
        return state
    except Exception as e:
        # If candidates were already switched live and verification
        # then blew up, put the previous verified config back instead
        # of leaving unverified lines serving the subscription.
        if previous_doc and publish_fn:
            try:
                publish_fn(previous_doc)
                print("restored previous mihomo config after failure", flush=True)
            except Exception as restore_error:
                print("restore previous config failed:", restore_error, flush=True)
        old = load_json(STATE_PATH, {})
        if not isinstance(old, dict):
            old = {}
        old.update({"ok": False, "last_error": str(e)[:1000],
                    "last_error_at": int(time.time()), "reason": reason})
        try:
            save_json(STATE_PATH, old)
        except Exception as save_error:
            print("state save failed:", save_error, flush=True)
        print("refresh failed:", e, flush=True)
        return old
    finally:
        refresh_lock.release()


def public_base(config):
    scheme, host, port = config["public_scheme"], config["public_host"], int(config["public_port"])
    if (scheme == "https" and port == 443) or (scheme == "http" and port == 80):
        return f"{scheme}://{host}"
    return f"{scheme}://{host}:{port}"


def node_name(cc, suffix=""):
    return f"{flag(cc)} {COUNTRY_NAMES.get(cc, cc)}家宽{suffix}".strip()


def effective_countries(config, state):
    order = state.get("countries_order") or []
    return order if order else list(config["countries"])


def subscription_nodes(config):
    state = load_json(STATE_PATH, {})
    nodes = []
    for cc in effective_countries(config, state):
        item = (state.get("countries") or {}).get(cc) or {}
        gateways = item.get("gateways") or []
        if not gateways:
            continue
        group_ver = item.get("verification") or {}
        first_ver = (gateways[0].get("verification") or {}) if gateways else {}
        # Only verified residential exits enter the subscription.
        # is_residential must be True: unknown (ippure query failed)
        # is not good enough to present a line as residential.
        if first_ver.get("ok") and first_ver.get("is_residential") is True:
            nodes.append((cc, ""))
        elif group_ver.get("ok") and group_ver.get("is_residential") is True:
            nodes.append((cc, ""))
        for k in range(2, min(len(gateways), 6) + 1):
            ver = gateways[k - 1].get("verification") or {}
            if ver.get("ok") and ver.get("is_residential") is True:
                nodes.append((cc, str(k)))
    return nodes


# ---- Subscription liveness probe ------------------------------------
# A verified volunteer line can die minutes later; the verify cache
# (1h) alone would keep serving it. Before a subscription is handed
# out, each published line gets a quick end-to-end probe through its
# socks verify port (generate_204, short timeout, parallel). Lines
# that fail are dropped from THIS response only; state is untouched,
# so a transient hiccup does not delete a good line permanently.
# Results are cached briefly so repeated subscription pulls (clients
# auto-update) do not re-probe every time.
_probe_cache = {"at": 0, "alive": {}, "state_at": None}
_probe_lock = threading.Lock()
_probe_run_lock = threading.Lock()


def _probe_line(cc, idx, suffix):
    # suffix "" is the country fallback group (socks 22000+idx).
    # Suffix k (2..6) is the fallback group starting at gateway index
    # k-1 (0-based); probing that gateway's own verify port
    # (23000+idx*10+(k-1)) tells whether its first line is alive. If
    # the first line is dead the fallback group may still serve via
    # the next line, so a failed first probe gets one retry through
    # the group port before the node is dropped.
    if suffix == "":
        port = 22000 + idx
    else:
        port = 23000 + idx * 10 + (int(suffix) - 1)
    try:
        curl_via_socks(port, "https://www.gstatic.com/generate_204", timeout=6)
        return True
    except Exception:
        pass
    if suffix:
        try:
            curl_via_socks(22000 + idx,
                           "https://www.gstatic.com/generate_204", timeout=6)
            return True
        except Exception:
            pass
    return False


def live_subscription_nodes(config):
    nodes = subscription_nodes(config)
    if not nodes:
        return nodes
    state = load_json(STATE_PATH, {})
    if not isinstance(state, dict):
        state = {}
    order = effective_countries(config, state)
    ttl = config["probe_cache_seconds"]
    state_at = state.get("updated_at")
    now = time.time()
    with _probe_lock:
        if (now - _probe_cache["at"] < ttl and _probe_cache["alive"]
                and _probe_cache["state_at"] == state_at):
            alive = _probe_cache["alive"]
            live = [(cc, suf) for cc, suf in nodes if alive.get((cc, suf), True)]
            # Cached all-dead must fall back too, never empty.
            return live or nodes
    # Singleflight: concurrent subscription pulls share one probe run.
    with _probe_run_lock:
        now = time.time()
        with _probe_lock:
            if (now - _probe_cache["at"] < ttl and _probe_cache["alive"]
                    and _probe_cache["state_at"] == state_at):
                alive = _probe_cache["alive"]
                live = [(cc, suf) for cc, suf in nodes
                        if alive.get((cc, suf), True)]
                return live or nodes
        jobs = [(cc, order.index(cc) if cc in order else 0, suf)
                for cc, suf in nodes]
        alive = {}
        with ThreadPoolExecutor(max_workers=min(12, len(jobs))) as pool:
            for (cc, suf), ok in zip(nodes,
                                     pool.map(lambda j: _probe_line(*j), jobs)):
                alive[(cc, suf)] = ok
        with _probe_lock:
            _probe_cache["at"] = now
            _probe_cache["alive"] = alive
            _probe_cache["state_at"] = state_at
    live = [(cc, suf) for cc, suf in nodes if alive.get((cc, suf))]
    # Never hand out an empty subscription because probing itself
    # failed (core down, network blip): fall back to verified list.
    return live or nodes


def vless_link(cc, config, suffix=""):
    q = {"encryption": "none", "type": "ws", "path": f"/ws/{cc.lower()}{suffix}"}
    if config["public_scheme"] == "https":
        q.update({"security": "tls", "sni": config["public_host"], "host": config["public_host"]})
    else:
        q["security"] = "none"
    return (f"vless://{config['uuid']}@{config['public_host']}:{config['public_port']}?"
            + urllib.parse.urlencode(q) + "#" + urllib.parse.quote(node_name(cc, suffix)))


def cf_node(config):
    """Published pool B node, only while its landing host stays verified."""
    if not pool_b_enabled(config):
        return None
    state = load_json(STATE_PATH, {})
    pool_state = state.get("cf_pool") or {}
    published = pool_state.get("published")
    if not published or not config.get("cf_pages_host"):
        return None
    if published.get("proxyip") != config.get("cf_proxyip"):
        return None
    return published


def cf_node_name(node):
    cc = node.get("exit_country") or ""
    return f"{flag(cc)} CF借出口{COUNTRY_NAMES.get(cc, cc)}".strip()


def cf_vless_link(config, node):
    host = config["cf_pages_host"]
    q = {"encryption": "none", "type": "ws", "path": "/",
         "security": "tls", "sni": host, "host": host}
    return (f"vless://{config['uuid']}@{host}:443?"
            + urllib.parse.urlencode(q) + "#"
            + urllib.parse.quote(cf_node_name(node)))


def clash_yaml(config):
    lines = ["mixed-port: 7890", "allow-lan: false", "mode: rule", "proxies:"]
    names = []
    for cc, suffix in live_subscription_nodes(config):
        name = node_name(cc, suffix); names.append(name)
        lines += [f"  - name: {json.dumps(name, ensure_ascii=False)}", "    type: vless",
                  f"    server: {config['public_host']}", f"    port: {config['public_port']}",
                  f"    uuid: {config['uuid']}", "    udp: true",
                  f"    tls: {'true' if config['public_scheme'] == 'https' else 'false'}",
                  "    network: ws", "    ws-opts:", f"      path: /ws/{cc.lower()}{suffix}"]
        if config["public_scheme"] == "https":
            lines += ["      headers:", f"        Host: {config['public_host']}"]
    node = cf_node(config)
    if node:
        name = cf_node_name(node); names.append(name)
        host = config["cf_pages_host"]
        lines += [f"  - name: {json.dumps(name, ensure_ascii=False)}", "    type: vless",
                  f"    server: {host}", "    port: 443",
                  f"    uuid: {config['uuid']}", "    udp: true",
                  "    tls: true", f"    servername: {host}",
                  "    network: ws", "    ws-opts:", "      path: /",
                  "      headers:", f"        Host: {host}"]
    if not names:
        # First mining round may not have finished; an empty proxy
        # group makes some clients reject the whole subscription.
        names = ["DIRECT"]
    lines += ["proxy-groups:", "  - name: 家宽云", "    type: select", "    proxies:"]
    lines += [f"      - {json.dumps(n, ensure_ascii=False)}" for n in names]
    lines += ["rules:", "  - MATCH,家宽云", ""]
    return "\n".join(lines)


def password_ok(password, encoded):
    try:
        algo, iterations, salt, digest = encoded.split("$", 3)
        calc = hashlib.pbkdf2_hmac(algo, password.encode(), bytes.fromhex(salt), int(iterations))
        return hmac.compare_digest(calc.hex(), digest)
    except Exception:
        return False


def session_value(config):
    msg = (f"admin:v{config.get('session_version', 1)}:"
           + config["sub_token"]).encode()
    return hmac.new(config["controller_secret"].encode(), msg, hashlib.sha256).hexdigest()


def qr_svg(url):
    try:
        import segno
        out = io.BytesIO()
        segno.make(url, error="m").save(out, kind="svg", scale=6, border=4,
                                         dark="#000000", light="#ffffff")
        return out.getvalue().decode()
    except Exception:
        return ""


def sub_block(label, url, key):
    svg = qr_svg(url)
    download = ""
    if svg:
        download = (f'<a class=dl download="jiakuanyun-{key}-qr.svg" '
                    f'href="data:image/svg+xml;base64,{base64.b64encode(svg.encode()).decode()}">下载二维码</a>')
    return f"""<p>{label}</p><code class=copy id=sub-{key}>{html.escape(url)}</code>
    <div class=actions><button type=button onclick="copySub('sub-{key}',this)">一键复制</button>
    <button type=button onclick="toggleQr('qr-{key}',this)">二维码</button>{download}</div>
    <div class=qr id=qr-{key} hidden>{svg}</div>"""


def mask_ip(ip):
    parts = str(ip or "").split(".")
    if len(parts) == 4:
        return f"{parts[0]}.{parts[1]}.*.*"
    return "***"


def dashboard(config, state, is_admin):
    cards = []
    for cc in effective_countries(config, state):
        item = (state.get("countries") or {}).get(cc, {})
        ver = item.get("verification") or {}
        gateways = item.get("gateways") or []
        status = "在线" if ver.get("ok") else ("待验证" if gateways else "暂无线路")
        cls = "ok" if ver.get("ok") else ("warn" if gateways else "bad")
        rows = "".join(
            f"<li><code>{html.escape(g.get('ip','') if is_admin else mask_ip(g.get('ip','')))}</code><span>{html.escape((g.get('operator') or '')[:42])}</span>"
            f"<b>{g.get('speed_mbps',0)} Mbps</b></li>" for g in gateways)
        detail = ""
        if ver.get("exit_ip"):
            exit_ip = ver["exit_ip"] if is_admin else mask_ip(ver["exit_ip"])
            detail = (f"出口 {html.escape(str(exit_ip))} · {html.escape(str(ver.get('org') or ''))}"
                      f" · 延迟 {ver.get('delay_ms') or '-'}ms")
            if ver.get("is_residential") is not None:
                detail += f" · 住宅 {ver['is_residential']} · 欺诈分 {ver.get('fraud_score')}"
        cards.append(f"""<section class=card><div class=head><h2>{flag(cc)} {COUNTRY_NAMES.get(cc,cc)}</h2>
        <span class="badge {cls}">{status}</span></div><p>{html.escape(detail or '等待本轮端到端验证')}</p>
        <ul>{rows or '<li>本轮没有合格网关，不用别国顶替</li>'}</ul></section>""")
    pool_state = state.get("cf_pool") or {}
    pool_nodes = (pool_state.get("nodes") or []) if pool_b_enabled(config) else []
    if pool_nodes:
        published = pool_state.get("published") or {}
        live = bool(published and config.get("cf_pages_host")
                    and published.get("proxyip") == config.get("cf_proxyip"))
        deploy_status = pool_state.get("deploy_status") or ""
        status = "在线" if live else {
            "throttled": "落地已失效，节流等待重部署",
            "blocked": "部署被拒，冷却中",
            "blocked_cooldown": "部署被拒，冷却中",
            "no_credentials": "已挖到，未填 CF 账号",
            "deploy_error": "部署失败，下一轮自动重试",
            "front_door_down": "前台失效，等待重部署",
            "no_nodes": "本轮没挖到可用落地",
        }.get(deploy_status, "已挖到，待部署前台")
        cls = "ok" if live else "warn"
        # Group exits by country, like pool A: one card per country.
        # The published country comes first; the rest keep mining order
        # (score, then delay). One Pages front door binds one landing,
        # so only the published exit is in the subscription.
        groups = {}
        for n in pool_nodes:
            groups.setdefault(n.get("exit_country") or "", []).append(n)
        published_cc = published.get("exit_country") if live else None
        ordered_cc = sorted(groups, key=lambda cc: cc != published_cc)
        published_note = ""
        if live:
            pub_ip = published.get("proxyip", "") if is_admin else mask_ip(published.get("proxyip", ""))
            published_note = (f"当前发布：{flag(published_cc)} "
                              f"{COUNTRY_NAMES.get(published_cc, published_cc)}"
                              f"（{html.escape(str(pub_ip))}），"
                              "已进入订阅；其余国家为已验证出口。")
        cards.append(f"""<section class=card><div class=head><h2>☁️ CF借出口</h2>
        <span class="badge {cls}">{status}</span></div>
        <p>公开落地池筛出的真家宽出口，只对套 Cloudflare 的网站生效；候选 {pool_state.get('candidates',0)} 个，实拨验证通过 {pool_state.get('verified',0)} 个，按国家分组如下。{published_note}</p>
        </section>""")
        for cc in ordered_cc:
            exits = groups[cc]
            is_published = live and cc == published_cc
            badge = "发布中" if is_published else f"{len(exits)} 个出口"
            badge_cls = "ok" if is_published else "warn"
            detail = ("当前订阅发布中，只对套 Cloudflare 的网站生效"
                      if is_published else "实拨验证通过，暂未发布")
            rows = ""
            for n in exits:
                mark = (" · <span class=ok>发布中</span>"
                        if is_published
                        and n.get("proxyip") == published.get("proxyip") else "")
                rows += (f"<li><code>{html.escape(n.get('exit_ip','') if is_admin else mask_ip(n.get('exit_ip','')))}</code>"
                         f"<span>{html.escape((n.get('org') or '')[:42])}{mark}</span>"
                         f"<b>{n.get('delay_ms','-')}ms</b></li>")
            cards.append(f"""<section class=card><div class=head><h2>{flag(cc)} {COUNTRY_NAMES.get(cc, cc)} · CF借出口</h2>
        <span class="badge {badge_cls}">{badge}</span></div><p>{detail}</p>
        <ul>{rows}</ul></section>""")
    updated = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(state.get("updated_at", 0))) if state.get("updated_at") else "尚未完成"
    admin = ""
    if is_admin:
        base = public_base(config)
        admin = f"""<section class=panel><h2>管理员</h2>
        {sub_block('小火箭订阅', base + '/sub/' + config['sub_token'], 'shadowrocket')}
        {sub_block('Clash Meta 订阅', base + '/clash/' + config['sub_token'], 'clash')}
        <form method=post action=/admin/refresh><button>立即拉新换血</button></form>
        <form method=post action=/admin/logout><button>退出登录</button></form></section>"""
    else:
        admin = """<section class=panel><h2>管理员登录</h2><form method=post action=/admin/login>
        <input type=password name=password placeholder=管理员密码 required><button>登录</button></form></section>"""
    error = f"<p class=error>{html.escape(state.get('last_error',''))}</p>" if state.get("last_error") else ""
    return f"""<!doctype html><html lang=zh-CN data-theme=dark><head><meta charset=utf-8>
<meta name=viewport content="width=device-width,initial-scale=1"><title>家宽云</title>
<script>try{{document.documentElement.dataset.theme=localStorage.getItem('jiakuanyun-theme')||'dark'}}catch(e){{}}</script>
<style>
:root{{--bg:#070a09;--glow:#12301d;--card:rgba(16,23,19,.92);--line:#213028;--text:#edf7f0;--muted:#9db3a5;--green:#00ff41;--warn:#ffd166;--bad:#ff6b6b;--code:#b7ffc7;--field:#0a0f0c;--shadow:#0008}}
html[data-theme=light]{{--bg:#f4f7f4;--glow:#d9f2df;--card:rgba(255,255,255,.94);--line:#cfe0d4;--text:#12211a;--muted:#5a7264;--green:#00a82e;--warn:#b97d00;--bad:#d92d20;--code:#007a22;--field:#eef4ef;--shadow:#9db3a555}}
*{{box-sizing:border-box}}body{{margin:0;background:radial-gradient(circle at top,var(--glow),var(--bg) 55%);color:var(--text);font-family:system-ui,-apple-system,'PingFang SC','Microsoft YaHei',sans-serif}}
main{{max-width:1180px;margin:auto;padding:34px 18px 60px}}h1{{font-size:44px;margin:0}}h1 span{{color:var(--green)}}
.sub{{color:var(--muted);margin:8px 0 26px}}.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(310px,1fr));gap:16px}}
.card,.panel{{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:20px;box-shadow:0 16px 40px var(--shadow)}}
.head{{display:flex;justify-content:space-between;align-items:center}}h2{{margin:0}}.badge{{border:1px solid var(--line);border-radius:999px;padding:4px 10px;font-size:13px}}
.ok{{color:var(--green)}}.warn{{color:var(--warn)}}.bad{{color:var(--bad)}}p{{color:var(--muted);line-height:1.6}}
ul{{list-style:none;padding:0;margin:14px 0 0}}li{{display:grid;grid-template-columns:118px 1fr auto;gap:8px;padding:9px 0;border-top:1px solid var(--line);font-size:13px}}
li span{{color:var(--muted);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}}code{{color:var(--code);word-break:break-all}}
.panel{{margin-top:16px}}input,button{{font:inherit;border-radius:10px;padding:11px 14px}}input{{background:var(--field);color:var(--text);border:1px solid var(--line);min-width:240px}}
button{{background:var(--green);border:0;font-weight:700;cursor:pointer;margin-left:8px}}.copy{{display:block;background:var(--field);border:1px solid var(--line);padding:12px;border-radius:10px}}
#theme-toggle{{position:fixed;top:16px;right:16px;margin:0;background:var(--card);color:var(--text);border:1px solid var(--line);font-weight:400;z-index:10}}
.actions{{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:10px 0 4px}}.actions button{{margin:0}}
.actions .dl{{color:var(--green);text-decoration:none;border:1px solid var(--line);border-radius:10px;padding:11px 14px;background:var(--card)}}
.qr{{margin:12px 0}}.qr svg{{width:260px;height:260px;max-width:80vw;background:#fff;padding:16px;box-sizing:content-box}}
.error{{color:var(--bad)}}footer{{color:var(--muted);font-size:13px;margin-top:24px;line-height:1.7}}
@media(max-width:640px){{h1{{font-size:34px}}li{{grid-template-columns:1fr auto}}li span{{display:none}}button{{margin:8px 0 0}}#theme-toggle{{margin:0}}}}
</style></head><body><button id=theme-toggle type=button>白天</button><main><h1>家宽<span>云</span></h1>
<p class=sub>自动挖取多国志愿者家庭宽带出口 · 固定订阅 · 废线自动切换 · 最后更新 {updated}</p>{error}
<div class=grid>{''.join(cards)}</div>{admin}
<footer>志愿者出口会下线或更换 IP，系统会自动测活、切换和拉新，但不能承诺永不波动。请勿用公共志愿者出口登录主力银行、券商或大额支付账号。</footer>
</main><script>
var t=document.getElementById('theme-toggle');
function paint(){{t.textContent=document.documentElement.dataset.theme==='light'?'黑夜':'白天'}}
t.onclick=function(){{var next=document.documentElement.dataset.theme==='light'?'dark':'light';
document.documentElement.dataset.theme=next;try{{localStorage.setItem('jiakuanyun-theme',next)}}catch(e){{}}paint()}};
paint();
function copySub(id,btn){{var text=document.getElementById(id).textContent.trim();
function done(){{btn.textContent='已复制';setTimeout(function(){{btn.textContent='一键复制'}},1600)}}
if(navigator.clipboard&&navigator.clipboard.writeText){{navigator.clipboard.writeText(text).then(done,function(){{fallback()}})}}else{{fallback()}}
function fallback(){{var ta=document.createElement('textarea');ta.value=text;document.body.appendChild(ta);
ta.select();try{{document.execCommand('copy');done()}}catch(e){{btn.textContent='复制失败，长按链接复制'}}ta.remove()}}}}
function toggleQr(id,btn){{var el=document.getElementById(id);el.hidden=!el.hidden;
btn.textContent=el.hidden?'二维码':'收起二维码'}}
</script></body></html>"""


_login_failures = {}
_login_lock = threading.Lock()


def _login_blocked(ip):
    now = time.time()
    with _login_lock:
        hits = [t for t in _login_failures.get(ip, []) if now - t < 600]
        _login_failures[ip] = hits
        return len(hits) >= 10


def _login_failed(ip):
    with _login_lock:
        _login_failures.setdefault(ip, []).append(time.time())


class Handler(BaseHTTPRequestHandler):
    server_version = "jiakuanyun/1.0"

    def log_message(self, fmt, *args):
        # Never log subscription tokens: /sub/<token> and /clash/<token>
        # in docker logs would hand the subscription to anyone who
        # sees a log screenshot.
        msg = fmt % args
        msg = re.sub(r"/(sub|clash)/[^\s]+", r"/\1/<redacted>", msg)
        print(self.address_string(), msg, flush=True)

    def send_body(self, body, status=200, content_type="text/html; charset=utf-8", headers=None):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def is_admin(self):
        jar = cookies.SimpleCookie(self.headers.get("Cookie", ""))
        morsel = jar.get("jiakuanyun_admin")
        return bool(morsel and hmac.compare_digest(morsel.value, session_value(cfg())))

    def do_GET(self):
        try:
            self._get()
        except Exception as e:
            print("GET failed:", e, flush=True)
            try:
                self.send_body("服务暂时出错，请稍后重试。", 500,
                               "text/plain; charset=utf-8")
            except Exception:
                pass

    def _get(self):
        config, state = cfg(), load_json(STATE_PATH, {})
        if not isinstance(state, dict):
            state = {}
        path = urllib.parse.urlparse(self.path).path
        if path == "/health":
            return self.send_body(json.dumps({
                "ok": True,
                "updated_at": state.get("updated_at"),
                "last_error_at": state.get("last_error_at"),
                "refreshing": refresh_lock.locked(),
            }), content_type="application/json")
        if path == "/api/status":
            if not self.is_admin():
                return self.send_body("未登录", 403, "text/plain; charset=utf-8")
            return self.send_body(json.dumps(state, ensure_ascii=False),
                                  content_type="application/json")
        if path == "/sub/" + config["sub_token"]:
            links = [vless_link(cc, config, suffix)
                     for cc, suffix in live_subscription_nodes(config)]
            node = cf_node(config)
            if node:
                links.append(cf_vless_link(config, node))
            links = "\n".join(links)
            return self.send_body(base64.b64encode(links.encode()).decode(),
                                  content_type="text/plain; charset=utf-8")
        if path == "/clash/" + config["sub_token"]:
            return self.send_body(clash_yaml(config),
                                  content_type="text/yaml; charset=utf-8")
        if path == "/":
            return self.send_body(dashboard(config, state, self.is_admin()))
        return self.send_body("not found", 404, "text/plain")

    def do_POST(self):
        try:
            self._post()
        except Exception as e:
            print("POST failed:", e, flush=True)
            try:
                self.send_body("服务暂时出错，请稍后重试。", 500,
                               "text/plain; charset=utf-8")
            except Exception:
                pass

    def _post(self):
        config = cfg()
        length = _as_int(self.headers.get("Content-Length"), 0, 0, 10000)
        form = urllib.parse.parse_qs(
            self.rfile.read(length).decode("utf-8", "ignore"))
        path = urllib.parse.urlparse(self.path).path
        if path == "/admin/login":
            ip = self.client_address[0]
            if _login_blocked(ip):
                return self.send_body("登录失败次数太多，请 10 分钟后再试。",
                                      429, "text/plain; charset=utf-8")
            password = (form.get("password") or [""])[0]
            if password_ok(password, config["admin_password_hash"]):
                cookie = (f"jiakuanyun_admin={session_value(config)}; "
                          "Path=/; HttpOnly; SameSite=Lax; Max-Age=604800")
                if config["public_scheme"] == "https":
                    cookie += "; Secure"
                return self.send_body("", 303, headers={
                    "Location": "/", "Set-Cookie": cookie})
            _login_failed(ip)
            time.sleep(1)
            return self.send_body("密码错误", 403, "text/plain; charset=utf-8")
        if path == "/admin/logout":
            cookie = ("jiakuanyun_admin=; Path=/; HttpOnly; SameSite=Lax; "
                      "Max-Age=0")
            return self.send_body("", 303, headers={
                "Location": "/", "Set-Cookie": cookie})
        if path == "/admin/refresh":
            if not self.is_admin():
                return self.send_body("未登录", 403, "text/plain; charset=utf-8")
            if refresh_lock.locked():
                return self.send_body("正在刷新中，请稍等几分钟再看。",
                                      200, "text/plain; charset=utf-8")
            threading.Thread(target=refresh, args=("manual",),
                             daemon=True).start()
            return self.send_body("", 303, headers={"Location": "/"})
        return self.send_body("not found", 404, "text/plain")


def scheduler():
    while True:
        try:
            refresh("scheduled")
        except Exception as e:
            # A dead scheduler thread would leave the site looking
            # healthy while nodes silently stop updating.
            print("scheduler round failed:", e, flush=True)
        try:
            minutes = cfg()["refresh_minutes"]
        except Exception:
            minutes = 45
        time.sleep(minutes * 60)


def main():
    DATA.mkdir(parents=True, exist_ok=True)
    config = cfg()  # raises with a clear message if config is corrupt
    if not MIHOMO_PATH.exists():
        # A valid placeholder lets Mihomo start before the first refresh finishes.
        doc, _ = build_mihomo({}, config)
        save_json(MIHOMO_PATH, doc)
    try:
        state = load_json(STATE_PATH, {})
        sync_caddy(cfg(), effective_countries(cfg(), state))
    except Exception as e:
        print("initial caddy sync deferred:", e, flush=True)
    threading.Thread(target=scheduler, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()


if __name__ == "__main__":
    main()
