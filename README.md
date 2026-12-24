# 家宽云

一条命令在自己的 VPS 上部署一套自动挖取多国志愿者家庭宽带出口的系统：自动筛选、测活、故障切换、定时拉新，并生成个人网站与固定订阅。

> 本仓库只提供开源工具，不内置、不公开分享、不出售任何节点。出口来自公开的 VPN Gate 志愿者网关，请只在自己的 VPS 上自用。

## 快速开始

准备一台 Ubuntu 20.04+ / Debian 11+ VPS（x86 或 ARM 均可，建议至少 1 核 / 1GB 内存），然后：

```bash
git clone https://github.com/xi-lu-zou/jiakuanyun.git
cd jiakuanyun
bash install.sh
```

> 用 `bash install.sh` 就行，**不要** `chmod +x install.sh` 再 `./install.sh`：chmod 改了文件权限，以后 `git pull` 更新时会报本地改动冲突（真遇到了看下面「更新」里的解决办法）。

> ⚠️ 用浏览器自带终端（VNC/串行终端）安装时，**先关掉浏览器自动翻译**，否则终端输出会被翻成乱码（比如「是输 y」被翻成「是输出是」）。

安装脚本会按顺序互动询问（每一步都有默认值，**直接回车就用默认**；是/否问题输 `y` 或 `n`）：

1. **有没有域名？**（是输 `y`，否输 `n`）
   - 有：输入已解析到 VPS 的域名，自动启用 HTTPS，订阅使用域名。域名模式用 80/443，不再问端口。
   - 没有：自动检测 VPS 公网 IP，用 IP 建站和生成订阅。
     > ⚠️ IP 模式是 **http 明文**，订阅链接和管理员密码在传输中不加密。能绑域名就尽快绑域名（重跑 `bash install.sh` 选 `y` 填域名即可，订阅 token 不变）。
2. **网站端口**（只有 IP 模式 / 反代模式才问）：默认 80，脚本会先检测是否被占用，被占会列出空闲备选端口让你输序号选，不用懂端口。
   - ⚠️ 如果选了非 80 端口（如 8080）且网站打不开，去 VPS 面板「防火墙/安全组」放行该端口：动作 ACCEPT、协议 tcp、来源 `0.0.0.0/0`、端口填你选的端口。很多厂商默认只放行 22/80/443。
3. 要挖哪些国家（默认 `JP,KR,US,TH,VN`）。**默认只挖你选的国家**；想让脚本自动发现并挖取列表里出现的其他国家，在 `data/config.json` 里把 `auto_discover_countries` 改为 `true`（默认关，国家越多越吃内存，1G 机器慎开）。
4. 每个国家保留几条线路（默认 6 条，可填 1–6）。
5. 每隔多少分钟拉新换血（默认 45 分钟）。
6. **请自己设置管理员密码**（输入两次确认；直接回车则自动生成，安装结束时显示）。管理员密码用来登录网站查看订阅链接和手动拉新。
7. **选择模式**：
   - `1` 只用池 A（默认）：志愿者家庭宽带出口，零风险，不需要任何第三方账号。
   - `2` 池 A + 池 B：多一条 Cloudflare 借出口节点。选它会先说明风险，再让你填自己的 Cloudflare 账号 ID 和带 Pages 编辑权限的 API Token（Account → Cloudflare Pages: Edit）；回车跳过等于只用池 A。

装完会显示网站地址、小火箭订阅和 Clash Meta 订阅。**第一次挖家宽需要几分钟**，网站先打开、节点稍后出现是正常的。验收一下：

```bash
bash scripts/verify.sh
```

> ⚠️ **池 B 风险**：池 B 的前台部署在你自己的 Cloudflare 账号上（免费 Pages 项目，节点地址是 `*.pages.dev`）。Cloudflare 条款不允许把 Pages/Workers 当代理用，有被自动系统判为网络滥用、项目被删、甚至账号受限的可能。**强烈建议用单独注册的小号，不要用绑了重要域名的主账号。**真被封了，换个小号重新运行 `bash install.sh`，选模式 2 后按提示选择更换 Cloudflare 凭据填新账号即可，池 A 不受影响。
>
> **低风险策略**（脚本自动执行）：前台**只部署一次、尽量少改**——改变量再重新部署正是容易触发滥用拦截的动作。落地还活着就绝不换；落地失效后重部署最多每 24 小时一次（`cf_redeploy_min_hours`，可在 `data/config.json` 调）；部署被拒后冷却 7 天（`cf_block_cooldown_days`）不再尝试、不连环建新项目。宁可池 B 节点暂时下线，也不拿账号冒险。

如果 VPS 上已有 Nginx/Caddy 占用 80/443，脚本会询问是否使用本机反代模式；也可以直接：

```bash
bash install.sh --domain home.example.com --behind-proxy --port 18082
```

然后把现有反向代理的该域名转发到 `http://127.0.0.1:18082`，并保留 WebSocket Upgrade。

如果现有 443 是 nginx stream 的 SNI 透传（`ssl_preread`，不终止 TLS），把该域名的 SNI 转发到 `127.0.0.1:18443`，由家宽云的 Caddy 自己终止 TLS。这种情况下 ACME 验证进不来，需要手动签证书（例如 acme.sh 的 DNS 验证）放到 `data/certs/home.crt` 和 `data/certs/home.key`，并把 `data/config.json` 里的 `caddy_site` 改成你的域名；脚本每轮刷新生成 Caddyfile 时会自动带上这张证书。证书到期前记得手动续签并替换这两个文件。

非互动安装：

```bash
bash install.sh --domain home.example.com --countries JP,KR,US,TH,VN --yes
bash install.sh --ip --countries JP,KR,US --yes
# 池 A+池 B（先看上面的池 B 风险，建议用 CF 小号）：
bash install.sh --domain home.example.com --pool ab --cf-account <账号ID> --cf-token <Token> --yes
```

`--pool a`（默认）只用池 A；`--pool ab` 启用池 B。给了 `--cf-account/--cf-token` 视为 `--pool ab`。

## 它怎么工作

- 定时拉取 VPN Gate 公开服务器列表，只挖你选的国家（自动发现其他国家是可选开关 `auto_discover_countries`，默认关）。
- 按国家筛选候选网关，优先高分、低延迟、高带宽，并尽量分散到不同网段；学术机构出口会被降权。
- 用 Mihomo 的用户态 OpenVPN 出站常驻连接志愿者家宽，不需要 `/dev/net/tun`。
- 每国一个 `fallback` 组：10 秒测活，主线失效自动切同国备胎；每国最多把 6 条已验证住宅出口做成独立节点（日本家宽、日本家宽2……）。
- 只有端到端验证通过、且不是机房 IP 的出口才会进入订阅，假国家/机房出口不会冒充家宽。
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
bash scripts/verify.sh     # 验收：容器、健康、最近刷新、订阅节点数
docker compose down        # 停止（不删数据）
docker compose up -d       # 启动
```

重新运行 `bash install.sh` 可以修改域名、国家和拉新间隔，并会询问是否修改管理员密码；**已有设置会作为默认值，直接回车就沿用**，UUID 与订阅 token 也会保留。网站右上角有白天/黑夜模式开关，选择会被记住。

## 更新

```bash
cd jiakuanyun
git pull
bash install.sh   # 一路回车沿用旧设置，脚本会重建并重启容器
```

- 如果 `git pull` 报 `Your local changes to the following files would be overwritten by merge: install.sh`，那是之前 `chmod +x` 改了权限。先还原再拉：

  ```bash
  git checkout -- install.sh
  git pull
  bash install.sh
  ```

- 镜像版本在 `compose.yml` 里锁定了具体 tag（mihomo、caddy），不会被 `latest` 悄悄升级。想升级镜像：改 `compose.yml` 里对应镜像的 tag，然后 `docker compose pull && docker compose up -d`。app 镜像是本地构建的，更新代码后 `bash install.sh` 或 `docker compose up -d --build app` 即可。

## 备份与恢复

订阅 token、UUID、管理员密码哈希、池 B 凭据都在 `data/config.json` 里。备份它就能保住订阅链接不变：

```bash
cp data/config.json ~/jiakuanyun-config-backup.json   # 备份（里面有密钥，别公开分享）
```

恢复（比如换机器重装后）：

```bash
cp ~/jiakuanyun-config-backup.json data/config.json
docker compose up -d   # 已在运行时用 docker compose restart app
```

## 只卸载本项目

```bash
cd jiakuanyun
docker compose down -v --rmi all   # 只删家宽云自己的容器、卷、镜像
cd ..
rm -rf jiakuanyun                  # 删脚本目录（data/ 也在里面）
```

> ⚠️ `down -v` 会删掉 Caddy 的证书卷，`rm -rf jiakuanyun` 会删掉 `data/config.json`——**订阅配置就没了**，以后重装订阅链接会变。想保留先按上面「备份与恢复」备份 config。
>
> ⚠️ **不要**用 `docker system prune` 清理：那会删掉这台机器上**所有**没在运行的容器和镜像，你以前建的其他节点也会被清掉。只删家宽云用上面两行就够了。

## 故障排查

**网站打不开**

- 先在 VPS 本机验收：`bash scripts/verify.sh`。本机健康正常、外网打不开，基本是 **VPS 面板防火墙/安全组没放行端口**：去面板加规则，动作 ACCEPT、协议 tcp、来源 `0.0.0.0/0`、端口填你的网站端口（IP 模式选的端口，如 8080；域名模式放行 80 和 443）。很多厂商默认只放行 22/80/443，系统里的 ufw 放行了也没用，面板那层也要放。
- 域名模式打不开：先确认域名 A 记录已解析到 VPS 公网 IP，DNS 生效可能要等几分钟到几小时；解析没生效时证书也签不下来。
- 装的时候 80 被占：脚本会列出空闲备选端口输序号选，选完记得去面板放行那个端口（见上）。
- 终端输出是乱码/胡话：关掉浏览器自动翻译（地址栏翻译图标 → 从不翻译此网站），串行终端尤其明显。

**订阅没节点**

- 刚装完：第一次挖家宽需要几分钟，等一会儿在小火箭/Clash 里**更新订阅**。
- 装完超过 15 分钟还为 0：`bash scripts/verify.sh` 看最近刷新时间，`docker compose logs -f app` 看挖矿日志，或在网站登录后点「立即拉新换血」。
- 某个国家没有节点：本轮志愿者里没有合格的该国家住宅出口，网站会标「待验证/无可用线路」，等下一轮拉新，别拿别国线路冒充是设计如此。

**节点延迟低但连不上**

- 小火箭里测的延迟只是你手机到 VPS 的距离，不代表 VPS 到志愿者家宽那段通。志愿者随时会下线：换同国其他节点（日本家宽2、3……），或更新订阅——订阅下发前会探活剔除刚死的线路。
- 全部节点都连不上：先确认 VPS 本身能出网、`bash scripts/verify.sh` 容器都健康。

**二维码扫不出**

- 点网站上的「一键复制」把订阅链接粘到小火箭/Clash 里手动添加，一样用；二维码只是方便。
- 截图分享时订阅链接带 token，记得打码。

## 安全与边界

- 订阅链接带随机 token，管理员页面需要密码；请勿公开分享订阅。
- `data/config.json` 含 UUID、token 与密钥，已被 `.gitignore` 排除，绝不要提交到仓库。
- IP 模式是 http 明文，尽快绑域名启用 HTTPS。
- 志愿者家宽不是独享专线，会下线、换 IP 或波动；自动切换只能降低断流，不能保证永不波动。
- **不要用公共志愿者出口登录主力银行、券商或大额支付账号。**核心账号请用独享手机卡、eSIM 或自有宽带。
- 池 B 有 Cloudflare 封号/删项目风险（见上），请用小号；不确定就只用池 A。
- 实际速度取决于 VPS 线路、志愿者线路和本地网络。
- 请遵守所在地法律与 VPS 服务商条款，仅作个人学习和自用。

## 目录

```text
install.sh          互动式安装脚本（bash install.sh 运行，不要 chmod）
compose.yml         Mihomo + 管理服务 + Caddy（镜像锁定版本，资源按 1核1G 对齐）
app/manager.py      挖矿、验证、网站、订阅
scripts/verify.sh   本地验收（bash scripts/verify.sh）
data/               运行时配置与状态（不入库，备份 data/config.json）
```

## License

MIT
