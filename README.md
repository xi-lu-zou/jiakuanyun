# 家宽云

一条命令在自己的 VPS 上部署一套自动挖取多国志愿者家庭宽带出口的系统：自动筛选、测活、故障切换、定时拉新，并生成个人网站与固定订阅。

> 本仓库只提供开源工具，不内置、不公开分享、不出售任何节点。出口来自公开的 VPN Gate 志愿者网关，请只在自己的 VPS 上自用。

## 快速开始

准备一台 Ubuntu 20.04+ / Debian 11+ VPS（x86 或 ARM 均可，建议至少 1 核 / 1GB 内存），然后：

```bash
git clone https://github.com/xi-lu-zou/jiakuanyun.git
cd jiakuanyun
chmod +x install.sh
./install.sh
```

安装脚本会互动询问（每一步都有默认值，**直接回车就用默认**；是/否问题输 `y` 或 `n`）：

1. **有没有域名？**（是输 `y`，否输 `n`）
   - 有：输入已解析到 VPS 的域名，自动启用 HTTPS，订阅使用域名。
   - 没有：自动检测 VPS 公网 IP，用 IP 建站和生成订阅。网站端口默认 80，脚本会先检测是否被占用，被占会列出空闲备选端口让你输序号选。
   - ⚠️ 如果选了非 80 端口（如 8080）且网站打不开，去 VPS 面板「防火墙/安全组」放行该端口（协议 tcp、来源 `0.0.0.0/0`）。很多厂商默认只放行 22/80/443。
   - ⚠️ 用浏览器自带终端（VNC/串行终端）安装时，**先关掉浏览器自动翻译**，否则终端输出会被翻成乱码。
2. 要挖哪些国家（默认 `JP,KR,US,TH,VN`）。
3. 每个国家保留几条线路（默认 6 条）。
4. 每隔多少分钟拉新换血（默认 45 分钟）。
5. **请自己设置管理员密码**（输入两次确认；直接回车则自动生成，安装结束时显示）。管理员密码用来登录网站查看订阅链接和手动拉新。
6. **选择模式**：
   - `1` 只用池 A（默认）：志愿者家庭宽带出口，零风险，不需要任何第三方账号。
   - `2` 池 A + 池 B：多一条 Cloudflare 借出口节点。选它会先说明风险，再让你填自己的 Cloudflare 账号 ID 和带 Pages 编辑权限的 API Token（Account → Cloudflare Pages: Edit）；回车跳过等于只用池 A。

> ⚠️ **池 B 风险**：池 B 的前台部署在你自己的 Cloudflare 账号上（免费 Pages 项目，节点地址是 `*.pages.dev`）。Cloudflare 条款不允许把 Pages/Workers 当代理用，有被自动系统判为网络滥用、项目被删、甚至账号受限的可能。**强烈建议用单独注册的小号，不要用绑了重要域名的主账号。**真被封了，换个小号重新运行 `./install.sh` 填新账号即可，池 A 不受影响。
>
> **低风险策略**（脚本自动执行）：前台**只部署一次、尽量少改**——改变量再重新部署正是容易触发滥用拦截的动作。落地还活着就绝不换；落地失效后重部署最多每 24 小时一次（`cf_redeploy_min_hours`，可在 `data/config.json` 调）；部署被拒后冷却 7 天（`cf_block_cooldown_days`）不再尝试、不连环建新项目。宁可池 B 节点暂时下线，也不拿账号冒险。

如果 VPS 上已有 Nginx/Caddy 占用 80/443，脚本会询问是否使用本机反代模式；也可以直接：

```bash
./install.sh --domain home.example.com --behind-proxy --port 18082
```

然后把现有反向代理的该域名转发到 `http://127.0.0.1:18082`，并保留 WebSocket Upgrade。

非互动安装：

```bash
./install.sh --domain home.example.com --countries JP,KR,US,TH,VN --yes
./install.sh --ip --countries JP,KR,US --yes
# 池 A+池 B（先看上面的池 B 风险，建议用 CF 小号）：
./install.sh --domain home.example.com --pool ab --cf-account <账号ID> --cf-token <Token> --yes
```

`--pool a`（默认）只用池 A；`--pool ab` 启用池 B。给了 `--cf-account/--cf-token` 视为 `--pool ab`。

## 它怎么工作

- 定时拉取 VPN Gate 公开服务器列表。
- 按国家筛选候选网关，优先高分、低延迟、高带宽，并尽量分散到不同网段；学术机构出口会被降权。
- 用 Mihomo 的用户态 OpenVPN 出站常驻连接志愿者家宽，不需要 `/dev/net/tun`。
- 每国一个 `fallback` 组：10 秒测活，主线失效自动切同国备胎；每国最多把 6 条已验证住宅出口做成独立节点（日本家宽、日本家宽2……）。
- 配置之外的国家只要志愿者列表里出现就会被自动发现并挖取；只有端到端验证通过、且不是机房 IP 的出口才会进入订阅，假国家/机房出口不会冒充家宽。
- 每 45 分钟（可配置）拉新；拉取或配置校验失败时保留旧线路，不误清空。
- 验证带缓存（`data/verify-cache.json`）：每轮只真连验证没验证过的新候选，已验证通过的线路直接沿用结果（默认 1 小时后抽查复验，`verify_cache_hours`），验证失败的线路冷却 45 分钟再试（`verify_fail_cooldown_minutes`），所以拉新一轮通常很快，网站不会长时间挂「待验证」。
- 热重载后对新候选逐条端到端验证（24 并发）：真实出口 IP/国家、住宅属性与欺诈分。
- 池 B（仅 `--pool ab` 时）：全自动挖公开落地池、筛真家宽出口，把前台部署为你自己 Cloudflare 账号上的 Pages 项目（`*.pages.dev`），节点以「CF借出口」进入同一份订阅；只用池 A 时完全不跑池 B、不出 CF 节点。落地用的是实拨验证过的裸 IP（不用落地池域名——域名解析会轮换，出口不可控、可能悄悄变成机房或别国），且只对套 Cloudflare 的网站生效，非 CF 网站走 WARP 出口。网站上池 B 出口按国家分组展示（每国保留最佳几个），当前发布中的落地会标注「发布中」；一个 Pages 前台只能绑一个落地，所以订阅里同一时间只有一个 CF借出口节点。
- 网站展示国家、运营商、出口、延迟和存活状态；订阅链接固定不变。
- 支持 Shadowrocket（小火箭）与 Clash Meta 订阅。订阅下发前会对每条已发布线路做一次快速探活（结果缓存 2 分钟，`probe_cache_seconds`），刚下线的死节点会被剔除，不会把验证通过但已失效的线路发给客户端；探活全失败时回退到已验证列表，不发空订阅。
- 节点延迟只代表你到 VPS 的距离，不代表出口可用；某条线路连不上时换同国其他节点，或等下一轮拉新。

某国本轮没有合格网关时，网站会如实标注，不会拿别国线路冒充。

## 常用命令

```bash
docker compose ps
docker compose logs -f app core web
./scripts/verify.sh
docker compose down        # 停止
docker compose up -d       # 启动
```

重新运行 `./install.sh` 可以修改域名、国家和拉新间隔，并会询问是否修改管理员密码；已有 UUID 与订阅 token 会保留。网站右上角有白天/黑夜模式开关，选择会被记住。

## 安全与边界

- 订阅链接带随机 token，管理员页面需要密码；请勿公开分享订阅。
- `data/config.json` 含 UUID、token 与密钥，已被 `.gitignore` 排除，绝不要提交到仓库。
- 志愿者家宽不是独享专线，会下线、换 IP 或波动；自动切换只能降低断流，不能保证永不波动。
- **不要用公共志愿者出口登录主力银行、券商或大额支付账号。**核心账号请用独享手机卡、eSIM 或自有宽带。
- 池 B 有 Cloudflare 封号/删项目风险（见上），请用小号；不确定就只用池 A。
- 实际速度取决于 VPS 线路、志愿者线路和本地网络。
- 请遵守所在地法律与 VPS 服务商条款，仅作个人学习和自用。

## 目录

```text
install.sh          互动式安装脚本
compose.yml         Mihomo + 管理服务 + Caddy
app/manager.py      挖矿、验证、网站、订阅
scripts/verify.sh   本地验收
data/               运行时配置与状态（不入库）
```

## License

MIT
