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

安装脚本会互动询问：

1. **有没有域名？**
   - 有：输入已解析到 VPS 的域名，自动启用 HTTPS，订阅使用域名。
   - 没有：自动检测 VPS 公网 IP，用 IP 建站和生成订阅。
2. 要挖哪些国家（默认 `JP,KR,US,TH,VN`）。
3. 每个国家保留几条线路（默认 6 条）。
4. 每隔多少分钟拉新换血（默认 45 分钟）。
5. **请自己设置管理员密码**（输入两次确认；直接回车则自动生成，安装结束时显示）。管理员密码用来登录网站查看订阅链接和手动拉新。

如果 VPS 上已有 Nginx/Caddy 占用 80/443，脚本会询问是否使用本机反代模式；也可以直接：

```bash
./install.sh --domain home.example.com --behind-proxy --port 18082
```

然后把现有反向代理的该域名转发到 `http://127.0.0.1:18082`，并保留 WebSocket Upgrade。

非互动安装：

```bash
./install.sh --domain home.example.com --countries JP,KR,US,TH,VN --yes
./install.sh --ip --countries JP,KR,US --yes
```

## 它怎么工作

- 定时拉取 VPN Gate 公开服务器列表。
- 按国家筛选候选网关，优先高分、低延迟、高带宽，并尽量分散到不同网段；学术机构出口会被降权。
- 用 Mihomo 的用户态 OpenVPN 出站常驻连接志愿者家宽，不需要 `/dev/net/tun`。
- 每国一个 `fallback` 组：10 秒测活，主线失效自动切同国备胎；每国最多把 6 条已验证住宅出口做成独立节点（日本家宽、日本家宽2……）。
- 配置之外的国家只要志愿者列表里出现就会被自动发现并挖取；只有端到端验证通过、且不是机房 IP 的出口才会进入订阅，假国家/机房出口不会冒充家宽。
- 每 45 分钟（可配置）拉新；拉取或配置校验失败时保留旧线路，不误清空。
- 热重载后逐国端到端验证：generate_204、真实出口 IP/国家、住宅属性与欺诈分。
- 网站展示国家、运营商、出口、延迟和存活状态；订阅链接固定不变。管理员登录后，小火箭与 Clash Meta 两个订阅都可一键复制、显示二维码并下载二维码图片。
- 支持 Shadowrocket（小火箭）与 Clash Meta 订阅。

某国本轮没有合格网关时，网站会如实标注，不会拿别国线路冒充。

### 池 B：Cloudflare 借出口（全自动）

除了志愿者池，脚本还会全自动挖公开落地池：解析各区域落地域名拿候选地址，按 ASN/机房标记粗筛，再逐个实拨验证真实出口（套 Cloudflare 的目标看到的出口 IP 与国家）。筛出的真家宽会在网站「CF借出口」卡片展示。

前台部署在你自己的 Cloudflare 账号（免费 Workers）：安装时脚本会问账号 ID 和一个带 Workers 编辑权限的 API Token，**只问这一次**，之后挖池、筛选、验证、部署、同步订阅全自动，不需要再点任何东西。直接回车跳过则只挖不建节点，以后重跑脚本可补。

丑话说清：借出口只对套 Cloudflare 的网站生效，落地机是陌生人的、随时可能消失；公开池绝大多数是机房段，真家宽是筛出来的稀有物种；频繁改配置重新部署可能触发 Cloudflare 滥用判定，所以脚本只在当前落地死了才换。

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
