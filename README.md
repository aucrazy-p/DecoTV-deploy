# DecoTV-deploy — DecoTV 一键部署与管理

为 [Decohererk/DecoTV](https://github.com/Decohererk/DecoTV)（基于最新版 LunaTV 二次开发、开箱即用的跨平台影视聚合播放站）提供的 VPS 一键部署脚本与管理菜单。

设计目标：

- **一键安装**：裸 Linux VPS 一条命令拉起，无需面板依赖
- **端口安全**：容器端口仅绑定 `127.0.0.1`，防火墙无需放行，公网访问走 1panel/OpenResty 反代
- **菜单管理**：安装/更新、状态、启停、日志、改端口、改密码、备份/恢复、切换存储、卸载，全在一个菜单里
- **认证固定**：只用 `password` 模式登录，不提供免登录开关，避免公网误开
- **镜像跟随 latest**：官方镜像 `ghcr.io/decohererk/decotv:latest`，可在 `.env` 改固定版本 tag

## 一键安装

国际网络 / 有代理：

```bash
curl -fsSL https://raw.githubusercontent.com/aucrazy-p/DecoTV-deploy/main/install.sh | bash
```

国内 VPS（raw 直连不通时，走 jsDelivr CDN）：

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/aucrazy-p/DecoTV-deploy@main/install.sh | bash
```

- `install.sh` 内部下载 `decotv.sh` 自动多源回退（raw 超时 5 秒即切 jsDelivr），下载后做 `bash -n` 语法校验才落位
- 未安装 docker 时交互模式下会询问是否自动装（`get.docker.com`）；非交互管道模式只给手动命令
- 安装完成后运行 `decotv` 进入菜单（等价 `bash /opt/decotv-deploy/decotv.sh`），选 `1) 安装 / 更新`

首次安装会依次询问：**宿主端口**（默认 3000）、**存储模式**（默认 localstorage）、**管理员账号/密码**。

## 管理菜单

```
========== DecoTV 管理菜单 ==========
 状态 未安装   选 1 开始安装
=====================================
 [ 服务 ]
   1) 安装 / 更新
   2) 状态
   3) 启动
   4) 停止
   5) 重启
   6) 查看日志
 [ 配置 ]
   7) 更改端口
   8) 修改管理员密码
   9) 存储模式设置
 [ 数据 ]
  10) 备份数据
  11) 恢复数据
 [ 其他 ]
  12) 卸载
   0) 退出
=====================================
```

也支持非交互子命令：`decotv status` / `decotv start` / `decotv stop` / `decotv restart` / `decotv logs` / `decotv install`。其余菜单项（改端口/改密码/备份/恢复/切存储/卸载）含交互确认，请走菜单。

安装完成后脚本会打印：本机访问地址、后台配置入口、反代必传头、数据/备份目录、管理命令。

## 目录结构（VPS 上）

| 路径 | 用途 |
|---|---|
| `/opt/decotv-deploy/decotv.sh` | 管理菜单脚本（`/usr/local/bin/decotv` 软链） |
| `/opt/decotv-deploy/.env` | 配置（`HOST_PORT` / `IMAGE` / `STORAGE_TYPE` / `USERNAME` / `PASSWORD` / `UPSTASH_URL` / `UPSTASH_TOKEN`），权限 600 |
| `/opt/decotv-deploy/docker-compose.yml` | 实际 compose（由 `decotv.sh` 生成） |
| `/opt/decotv-deploy/backups/` | 备份（保留最近 10 份） |
| `/opt/decotv/downloads/` | 下载转存缓存（挂容器 `/app/.cache/ffmpeg-downloads`） |
| `/opt/decotv/kvrocks-data/` | kvrocks 数据（挂 `/var/lib/kvrocks`） |
| `/opt/decotv/redis-data/` | redis 数据（挂 `/data`，需持久化） |

## 四种存储模式

| 模式 | 说明 | 是否推荐 |
|---|---|---|
| `localstorage` | 无需数据库，配置存浏览器 localStorage；清除浏览器数据会丢失，不支持多端同步 | 快速体验 / 单机自用 |
| `kvrocks` | 独立 kvrocks 容器（端口 6666），数据落盘、支持多端同步 | **推荐** |
| `redis` | redis 容器（端口 6379），已开 `--appendonly yes`，仍有一定丢数据风险 | 一般 |
| `upstash` | 外部 Upstash Redis（HTTPS ENDPOINT + TOKEN），不占本地资源 | 有外部服务时 |

切换模式（菜单 9）**不会迁移数据**，各模式数据不互通；旧数据目录保留但不挂载。从本地模式迁数据库模式，需手动导出配置再导入（见上游 README）。

> **kvrocks 排障**：`apache/kvrocks` 镜像把 `kvrocks.conf` 放在 `/var/lib/kvrocks/`，而脚本把宿主目录 bind mount 到该路径会遮蔽它。脚本启动前会自动从镜像 `docker cp` 一份配置到宿主目录，并把目录属主修正为 `999:999`（镜像以 `USER 999` 运行），由 `ensure_kvrocks_conf` 完成。若看到容器反复重启，按报错对症处理：
> ```bash
> # 报错1: Failed to load config ... kvrocks.conf: No such file or directory → 缺配置文件
> docker create --name kvrocks-conf-tmp apache/kvrocks
> docker cp kvrocks-conf-tmp:/var/lib/kvrocks/kvrocks.conf /opt/decotv/kvrocks-data/kvrocks.conf
> docker rm kvrocks-conf-tmp
>
> # 报错2: Failed opening file /var/lib/kvrocks/kvrocks_YYYY-MM-DD.log ... Permission denied → 目录属主不对
> chown -R 999:999 /opt/decotv/kvrocks-data
>
> cd /opt/decotv-deploy && docker compose -p decotv up -d --force-recreate decotv-kvrocks
> ```

## 认证与改密码

- 登录变量是 **`PASSWORD`**。上游 `.env.example` 里的 `ADMIN_PASSWORD` 只用于 m3u8 签名密钥兜底，不是登录密码——照抄那个名字会登不进去。
- 认证固定 `NEXT_PUBLIC_AUTH_MODE=password`、`PUBLIC_ALLOW_ADMIN=false`；菜单不提供免登录开关。DecoTV 的 `public` 免登录模式仅建议可信内网，公网开启风险极高，故本脚本禁止。
- 菜单 8 改的是 `PASSWORD` 并只重建 decotv 容器（不动数据库）。**数据库模式下如果 owner 账号已存在，改环境变量不会覆盖库里的密码**：请进 `/admin` 用户管理改；或先备份，再清空数据重新初始化。localstorage 模式改完用新密码重新登录，若浏览器缓存旧会话先清 Cookie。

## 1panel 反代参考（公网部署必读）

端口只绑 `127.0.0.1`，防火墙**无需放行**宿主端口。1panel → 网站 → 创建网站 → **反向代理**，代理地址填 `http://127.0.0.1:<端口>`。检测到 `1panel-network` 存在时脚本会自动加入该网络，备用可用容器名 `http://decotv:3000` 反代。

**必须传递以下头**，否则 HTTPS 下 Cookie 的 `Secure` 属性、m3u8 代理地址会出错：

```nginx
proxy_set_header Host $http_host;
proxy_set_header X-Forwarded-Host $http_host;
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;
```

注意：`https://域名:非443端口` 反代时务必传带端口的 `$http_host`，否则后续 m3u8 代理请求会丢端口。网站 SSL 页签申请证书并开启强制 HTTPS。

## 备份与恢复（菜单 10 / 11）

- 备份打包 `.env` + 实际 compose + 下载缓存 + 当前模式的数据目录，默认暂停容器保证一致性，保留最近 10 份。
- 恢复前当前数据目录自动转 `.bak-<时间戳>`，可回退；若备份包不完整会**回滚原数据**，不会让容器以空目录启动。
- localstorage 模式的配置在浏览器 localStorage 里，服务端备份**不含**这部分，清除浏览器数据仍需重新配置。

## 部署后第一步

 deployed 后是**空壳应用，无内置播放源**。登录进 `/admin` → 配置文件，填入 `api_site` 等配置（标准苹果 CMS V10 API 格式），否则搜不到任何内容。

## 免责声明

本项目仅为部署辅助脚本，上游 DecoTV 基于其自身许可发布。请勿用于违法内容传播，部署者自行承担内容合规责任。上游项目明确声明：不要在 B 站、小红书、微信公众号、抖音等平台发布视频或文章宣传该项目。
