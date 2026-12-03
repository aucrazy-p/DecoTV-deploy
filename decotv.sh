#!/usr/bin/env bash
# ============================================================
# DecoTV 管理菜单 (aucrazy-p/DecoTV-deploy)
# 上游项目: https://github.com/Decohererk/DecoTV
# 端口仅绑定 127.0.0.1, 公网访问走 1panel/OpenResty 反代
# 认证固定 password, 不提供免登录模式
# ============================================================

BASE_DIR="/opt/decotv-deploy"
DATA_ROOT="/opt/decotv"
DOWNLOADS_DIR="$DATA_ROOT/downloads"
KVROCKS_DIR="$DATA_ROOT/kvrocks-data"
REDIS_DIR="$DATA_ROOT/redis-data"
BACKUP_DIR="$BASE_DIR/backups"
ENV_FILE="$BASE_DIR/.env"
COMPOSE_FILE="$BASE_DIR/docker-compose.yml"
IMAGE="ghcr.io/decohererk/decotv:latest"
KVROCKS_IMAGE="apache/kvrocks"
REDIS_IMAGE="redis:alpine"
NETWORK="1panel-network"
BIN="/usr/local/bin/decotv"

C_G="\033[32m"; C_Y="\033[33m"; C_R="\033[31m"; C_C="\033[36m"; C_0="\033[0m"
info(){ echo -e "${C_G}[INFO]${C_0} $*"; }
warn(){ echo -e "${C_Y}[WARN]${C_0} $*"; }
err(){ echo -e "${C_R}[ERR ]${C_0} $*"; }

# ---- compose 命令封装 (运行时探测: 优先 v2 插件, 回退 v1) ----
dc(){
  if docker compose version >/dev/null 2>&1; then
    docker compose -p decotv -f "$COMPOSE_FILE" "$@"
  else
    docker-compose -p decotv -f "$COMPOSE_FILE" "$@"
  fi
}

# ---- .env 读写 ----
get_cfg(){
  local k="$1" d="${2:-}" v=""
  [ -f "$ENV_FILE" ] && v=$(grep "^${k}=" "$ENV_FILE" | head -n1 | cut -d= -f2- | tr -d '\r')
  echo "${v:-$d}"
}
set_cfg(){
  local k="$1" v="$2" esc
  # sed 替换需转义 \ & 和分隔符 |
  esc=$(printf '%s' "$v" | sed -e 's/[\\&|]/\\&/g')
  [ -f "$ENV_FILE" ] || touch "$ENV_FILE"
  if grep -q "^${k}=" "$ENV_FILE" 2>/dev/null; then
    sed -i "s|^${k}=.*|${k}=${esc}|" "$ENV_FILE"
  else
    echo "${k}=${v}" >> "$ENV_FILE"
  fi
}

# 生成 compose 环境变量行: 整个 KEY=value 用 YAML 单引号包裹
# 注意必须包整体, 写成 - PASSWORD='xxx' 时单引号会成为密码字面量的一部分
yaml_env(){
  local s="$1"
  s="${s//\'/\'\'}"
  printf "'%s'" "$s"
}

get_port(){ get_cfg HOST_PORT 3000; }
get_storage(){ get_cfg STORAGE_TYPE localstorage; }
container_status(){ docker inspect -f '{{.State.Status}}' decotv 2>/dev/null || echo "not-found"; }

# apache/kvrocks 镜像把 kvrocks.conf 放在 /var/lib/kvrocks/ 并由 entrypoint 用 -c 指定。
# 我们把宿主空目录 bind mount 到 /var/lib/kvrocks 会遮蔽镜像自带配置, 容器报
# "failed to open file /var/lib/kvrocks/kvrocks.conf" 无限重启。
# 启动前若宿主目录缺配置, 从镜像 docker cp 一份出来; 数据仍落同一目录, 备份逻辑不变。
# 另外镜像以 USER 999 (kvrocks) 运行, 宿主目录若属 root 则容器写不了每日日志和数据,
# 报 "Failed opening file /var/lib/kvrocks/kvrocks_YYYY-MM-DD.log: Permission denied"
# 并无限重启。故每次都修正属主为 999:999 (不能只在拷配置时做, 配置已存在时也要修)。
ensure_kvrocks_conf(){
  mkdir -p "$KVROCKS_DIR"
  chown -R 999:999 "$KVROCKS_DIR" 2>/dev/null || \
    warn "无法设置 $KVROCKS_DIR 属主为 999:999, 容器可能无法写数据/日志"
  [ -f "$KVROCKS_DIR/kvrocks.conf" ] && return 0
  local cid
  cid=$(docker create "$KVROCKS_IMAGE" 2>/dev/null) || {
    warn "无法从镜像提取 kvrocks.conf, 容器可能启动失败"; return 1;
  }
  if docker cp "$cid:/var/lib/kvrocks/kvrocks.conf" "$KVROCKS_DIR/kvrocks.conf" 2>/dev/null; then
    chown 999:999 "$KVROCKS_DIR/kvrocks.conf" 2>/dev/null || true
    info "已从镜像预置 kvrocks.conf 到 $KVROCKS_DIR"
  else
    warn "kvrocks.conf 提取失败, 容器可能启动失败"
  fi
  docker rm "$cid" >/dev/null 2>&1
}

probe(){
  local port; port=$(get_port)
  local code
  for _ in $(seq 1 10); do
    code=$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:${port}/" 2>/dev/null)
    if [ -n "$code" ] && [ "$code" != "000" ]; then echo "$code"; return 0; fi
    sleep 1
  done
  echo "000"
}

# ---- 按当前 .env 生成 compose (项目名由 dc() 固定 -p decotv, 不写顶层 name:) ----
gen_compose(){
  local port storage user pass image upurl uptoken has_net=0
  port=$(get_port)
  storage=$(get_storage)
  user=$(get_cfg USERNAME admin)
  pass=$(get_cfg PASSWORD "")
  image=$(get_cfg IMAGE "$IMAGE")
  upurl=$(get_cfg UPSTASH_URL "")
  uptoken=$(get_cfg UPSTASH_TOKEN "")
  docker network inspect "$NETWORK" >/dev/null 2>&1 && has_net=1

  mkdir -p "$BASE_DIR" "$DOWNLOADS_DIR"
  {
    echo "services:"
    echo "  decotv:"
    echo "    image: $image"
    echo "    container_name: decotv"
    echo "    restart: unless-stopped"
    echo "    ports:"
    echo "      - \"127.0.0.1:${port}:3000\""
    echo "    volumes:"
    echo "      - ${DOWNLOADS_DIR}:/app/.cache/ffmpeg-downloads"
    echo "    environment:"
    echo "      - $(yaml_env "PASSWORD=$pass")"
    # 认证固定, 不给免登录入口
    # 注意: 这两行必须在 case 之前, 否则 kvrocks/redis 分支里的 depends_on:
    # 之后的认证行会被 YAML 当成 depends_on 的服务名, compose 报 undefined service
    echo "      - NEXT_PUBLIC_AUTH_MODE=password"
    echo "      - PUBLIC_ALLOW_ADMIN=false"
    case "$storage" in
      kvrocks)
        echo "      - $(yaml_env "USERNAME=$user")"
        echo "      - NEXT_PUBLIC_STORAGE_TYPE=kvrocks"
        echo "      - KVROCKS_URL=redis://decotv-kvrocks:6666"
        echo "    depends_on:"
        echo "      - decotv-kvrocks"
        ;;
      redis)
        echo "      - $(yaml_env "USERNAME=$user")"
        echo "      - NEXT_PUBLIC_STORAGE_TYPE=redis"
        echo "      - REDIS_URL=redis://decotv-redis:6379"
        echo "    depends_on:"
        echo "      - decotv-redis"
        ;;
      upstash)
        echo "      - $(yaml_env "USERNAME=$user")"
        echo "      - NEXT_PUBLIC_STORAGE_TYPE=upstash"
        echo "      - $(yaml_env "UPSTASH_URL=$upurl")"
        echo "      - $(yaml_env "UPSTASH_TOKEN=$uptoken")"
        ;;
      *)
        echo "      - NEXT_PUBLIC_STORAGE_TYPE=localstorage"
        ;;
    esac
    echo "    logging:"
    echo "      driver: json-file"
    echo "      options:"
    echo "        max-size: \"10m\""
    echo "        max-file: \"3\""
    [ "$has_net" = 1 ] && { echo "    networks:"; echo "      - $NETWORK"; }

    case "$storage" in
      kvrocks)
        echo ""
        echo "  decotv-kvrocks:"
        echo "    image: $KVROCKS_IMAGE"
        echo "    container_name: decotv-kvrocks"
        echo "    restart: unless-stopped"
        echo "    volumes:"
        echo "      - ${KVROCKS_DIR}:/var/lib/kvrocks"
        echo "    logging:"
        echo "      driver: json-file"
        echo "      options:"
        echo "        max-size: \"10m\""
        echo "        max-file: \"3\""
        [ "$has_net" = 1 ] && { echo "    networks:"; echo "      - $NETWORK"; }
        ;;
      redis)
        echo ""
        echo "  decotv-redis:"
        echo "    image: $REDIS_IMAGE"
        echo "    container_name: decotv-redis"
        echo "    restart: unless-stopped"
        echo "    command: redis-server --appendonly yes"
        echo "    volumes:"
        echo "      - ${REDIS_DIR}:/data"
        echo "    logging:"
        echo "      driver: json-file"
        echo "      options:"
        echo "        max-size: \"10m\""
        echo "        max-file: \"3\""
        [ "$has_net" = 1 ] && { echo "    networks:"; echo "      - $NETWORK"; }
        ;;
    esac
    if [ "$has_net" = 1 ]; then
      echo ""
      echo "networks:"
      echo "  $NETWORK:"
      echo "    external: true"
    fi
  } > "$COMPOSE_FILE"

  if [ "$has_net" = 1 ]; then
    info "已加入 docker 网络 $NETWORK (备用: 1panel OpenResty 可用容器名反代)"
  else
    warn "未检测到 $NETWORK 网络, 仅绑定 127.0.0.1:${port}"
  fi
}

# ---------- 安装完成后打印关键信息 ----------
print_key_info(){
  local port; port=$(get_port)
  local storage; storage=$(get_storage)
  echo ""
  echo -e "${C_C}================== 关键信息 ==================${C_0}"
  echo -e " 访问地址(本机) : ${C_G}http://127.0.0.1:${port}${C_0}"
  echo -e " 存储模式       : ${C_G}${storage}${C_0}"
  echo -e " 首次配置       : 登录后进 ${C_G}/admin${C_0} -> 配置文件, 填 api_site 播放源 (部署后是空壳)"
  echo -e " 1panel 反代    : 网站类型选反向代理, 地址 ${C_G}http://127.0.0.1:${port}${C_0}"
  echo -e " 反代必传头     : Host \$http_host / X-Forwarded-Host \$http_host"
  echo -e "                  X-Forwarded-Proto \$scheme / X-Real-IP / X-Forwarded-For"
  echo -e "                  (HTTPS 公网必传, 否则 Cookie 与 m3u8 代理地址会出错)"
  echo -e " 数据目录       : $DATA_ROOT"
  echo -e " 备份目录       : $BACKUP_DIR (菜单 10 备份, 保留最近 10 份)"
  echo -e " 管理命令       : ${C_G}decotv${C_0} (等价: bash $BASE_DIR/decotv.sh)"
  echo -e " 防火墙         : 无需放行 ${port}, 端口仅绑定 127.0.0.1"
  echo -e " 认证           : 固定 password, 需输 PASSWORD 登录 (无免登录模式)"
  echo -e "${C_C}==============================================${C_0}"
}

# ---------- 1) 安装 / 更新 ----------
do_install(){
  if [ ! -f "$ENV_FILE" ]; then
    local p s u pw pw2 upurl uptoken
    read -rp "请设置宿主机端口 [默认 3000]: " p
    p=${p:-3000}
    if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
      err "端口不合法: $p"; return 1
    fi
    if command -v ss >/dev/null 2>&1 && ss -tln | grep -q ":${p} "; then
      err "端口 $p 已被占用, 请先释放或换一个 (查占用: ss -tlnp | grep $p)"; return 1
    fi
    echo ""
    echo "选择存储模式:"
    echo "  1) localstorage  最简, 配置存浏览器, 不支持多端同步"
    echo "  2) kvrocks       推荐, 数据落盘可备份, 支持多端同步"
    echo "  3) redis         需持久化, 数据风险略高"
    echo "  4) upstash       外部 Upstash Redis (HTTPS)"
    read -rp "请选择 [1]: " s
    case ${s:-1} in
      1) s=localstorage ;;
      2) s=kvrocks ;;
      3) s=redis ;;
      4) s=upstash ;;
      *) err "无效选择"; return 1 ;;
    esac
    if [ "$s" != localstorage ]; then
      read -rp "管理员账号 [默认 admin]: " u
      u=${u:-admin}
    fi
    while true; do
      read -rsp "设置管理员密码 (PASSWORD): " pw; echo
      [ -n "$pw" ] || { err "密码不能为空"; continue; }
      read -rsp "再输入一次确认: " pw2; echo
      [ "$pw" = "$pw2" ] && break
      err "两次密码不一致, 请重输"
    done
    if [ "$s" = upstash ]; then
      read -rp "Upstash HTTPS ENDPOINT: " upurl
      read -rp "Upstash TOKEN: " uptoken
    fi
    mkdir -p "$BASE_DIR" "$DATA_ROOT" "$BACKUP_DIR" "$DOWNLOADS_DIR" "$KVROCKS_DIR" "$REDIS_DIR"
    {
      echo "HOST_PORT=$p"
      echo "IMAGE=$IMAGE"
      echo "STORAGE_TYPE=$s"
      [ "$s" != localstorage ] && echo "USERNAME=$u"
      echo "PASSWORD=$pw"
      [ "$s" = upstash ] && { echo "UPSTASH_URL=$upurl"; echo "UPSTASH_TOKEN=$uptoken"; }
    } > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    info "配置已写入 $ENV_FILE (权限 600)"
  else
    info "已存在配置, 存储模式 $(get_storage), 端口 $(get_port), 执行更新..."
  fi

  gen_compose
  info "拉取镜像 ..."
  docker pull "$(get_cfg IMAGE "$IMAGE")" || { err "镜像拉取失败, 请检查网络或配置镜像加速"; return 1; }
  case "$(get_storage)" in
    kvrocks) docker pull "$KVROCKS_IMAGE" || warn "kvrocks 镜像拉取失败, 启动可能失败"; ensure_kvrocks_conf ;;
    redis)   docker pull "$REDIS_IMAGE"   || warn "redis 镜像拉取失败, 启动可能失败" ;;
  esac
  dc up -d || { err "容器启动失败, 可用菜单 6 查看日志"; return 1; }
  local code; code=$(probe)
  [ "$code" != "000" ] && info "服务已就绪 (HTTP $code)" || warn "容器已启动但本机探活未通过, 稍后可用菜单 2 查看"
  print_key_info
}

# ---------- 2) 状态 ----------
do_status(){
  local st; st=$(container_status)
  local port; port=$(get_port)
  echo -e "${C_C}---------------- 状态 ----------------${C_0}"
  if [ "$st" = "running" ]; then
    echo -e " 容器: ${C_G}运行中${C_0}"
  elif [ "$st" = "not-found" ]; then
    echo -e " 容器: ${C_R}未安装${C_0}"
  else
    echo -e " 容器: ${C_Y}$st${C_0}"
  fi
  echo " 端口: 127.0.0.1:${port} (仅本机)"
  echo " 存储: $(get_storage)"
  echo " 认证: password (固定)"
  echo " 数据: $DATA_ROOT"
  [ -d "$DATA_ROOT" ] && echo " 占用: $(du -sh "$DATA_ROOT" | cut -f1)"
  if [ "$st" = "running" ]; then
    local code; code=$(probe)
    if [ "$code" != "000" ]; then
      echo -e " 探活: ${C_G}HTTP $code OK${C_0}"
    else
      echo -e " 探活: ${C_R}失败${C_0} (可用菜单 6 查日志)"
    fi
  fi
  echo -e "${C_C}--------------------------------------${C_0}"
}

# ---------- 7) 更改端口 ----------
do_change_port(){
  local old; old=$(get_port)
  read -rp "当前端口 $old, 输入新端口: " np
  if ! [[ "$np" =~ ^[0-9]+$ ]] || [ "$np" -lt 1 ] || [ "$np" -gt 65535 ]; then
    err "端口不合法"; return 1
  fi
  [ "$np" = "$old" ] && { warn "端口未变化"; return 0; }
  if command -v ss >/dev/null 2>&1 && ss -tln | grep -q ":${np} "; then
    err "端口 $np 已被占用 (查占用: ss -tlnp | grep $np)"; return 1
  fi
  set_cfg HOST_PORT "$np"
  gen_compose
  dc up -d && info "端口已切换为 $np (127.0.0.1), 记得同步更新 1panel 反代地址"
}

# ---------- 8) 修改管理员密码 ----------
do_passwd(){
  [ -f "$ENV_FILE" ] || { err "尚未安装, 请先选 1) 安装 / 更新"; return 1; }
  local storage; storage=$(get_storage)
  if [ "$storage" != localstorage ]; then
    warn "数据库模式 ($storage): PASSWORD 用于首次初始化 owner 账号。"
    warn "若 owner 已存在, 改这里不会覆盖库里的密码, 请进 /admin 用户管理改, 或备份后重新初始化。"
  fi
  local pw pw2
  while true; do
    read -rsp "新管理员密码 (PASSWORD): " pw; echo
    [ -n "$pw" ] || { err "密码不能为空"; continue; }
    read -rsp "再输入一次确认: " pw2; echo
    [ "$pw" = "$pw2" ] && break
    err "两次密码不一致, 请重输"
  done
  set_cfg PASSWORD "$pw"
  gen_compose
  # 只重建 decotv, 不动数据库容器
  dc up -d --force-recreate decotv && info "密码已更新, 容器已重建"
  info "localstorage 模式: 用新密码重新登录; 若浏览器缓存了旧会话, 清 Cookie 后再登"
}

# ---------- 9) 备份数据 ----------
do_backup(){
  [ -f "$ENV_FILE" ] || { err "尚未安装, 无数据可备份"; return 1; }
  mkdir -p "$BACKUP_DIR"
  local stop=0 a
  read -rp "备份时暂停容器以保证数据一致? [Y/n]: " a
  case ${a:-Y} in
    [Yy]*) dc stop; stop=1 ;;
  esac

  local ts f
  ts=$(date +%Y%m%d-%H%M%S)
  f="$BACKUP_DIR/decotv-backup-$ts.tar.gz"

  # 只打包实际存在的目录, 多个 -C 分段切换基准目录
  local args=()
  [ -f "$ENV_FILE" ] && args+=(-C "$BASE_DIR" .env)
  [ -f "$COMPOSE_FILE" ] && args+=(-C "$BASE_DIR" docker-compose.yml)
  [ -d "$DOWNLOADS_DIR" ] && args+=(-C "$DATA_ROOT" downloads)
  case "$(get_storage)" in
    kvrocks) [ -d "$KVROCKS_DIR" ] && args+=(-C "$DATA_ROOT" kvrocks-data) ;;
    redis)   [ -d "$REDIS_DIR" ]   && args+=(-C "$DATA_ROOT" redis-data) ;;
    *)       [ -d "$KVROCKS_DIR" ] && args+=(-C "$DATA_ROOT" kvrocks-data)
             [ -d "$REDIS_DIR" ]   && args+=(-C "$DATA_ROOT" redis-data) ;;
  esac

  if [ ${#args[@]} -gt 0 ] && tar -czf "$f" "${args[@]}"; then
    info "备份完成: $f ($(du -sh "$f" | cut -f1))"
  else
    err "备份失败"
    [ "$stop" = 1 ] && dc up -d
    return 1
  fi
  [ "$stop" = 1 ] && dc up -d
  # 保留最近 10 份
  ls -1t "$BACKUP_DIR"/decotv-backup-*.tar.gz 2>/dev/null | tail -n +11 | while read -r old; do rm -f "$old"; done
  local storage; storage=$(get_storage)
  [ "$storage" = localstorage ] && warn "localstorage 模式: 配置存在浏览器 localStorage, 本备份不含浏览器端数据"
}

# ---------- 10) 恢复数据 ----------
do_restore(){
  local list
  list=$(ls -1t "$BACKUP_DIR"/decotv-backup-*.tar.gz 2>/dev/null)
  [ -n "$list" ] || { err "无可用备份"; return 1; }
  echo "可用备份(按时间倒序):"
  echo "$list" | nl -w2 -s') '
  read -rp "选择编号: " n
  local sel; sel=$(echo "$list" | sed -n "${n}p")
  [ -f "$sel" ] || { err "无效选择"; return 1; }
  warn "将用 $sel 覆盖当前配置与数据目录"
  read -rp "输入 YES 确认: " c
  [ "$c" = "YES" ] || { info "已取消"; return 0; }

  local stage; stage=$(mktemp -d)
  if ! tar -xzf "$sel" -C "$stage"; then
    err "备份包解压失败"; rm -rf "$stage"; return 1
  fi

  local ts; ts=$(date +%Y%m%d%H%M%S)
  dc stop
  local rollback=()
  # 当前文件/目录转 .bak, 记录回滚点
  if [ -f "$ENV_FILE" ]; then mv "$ENV_FILE" "${ENV_FILE}.bak-$ts"; rollback+=("${ENV_FILE}.bak-$ts|$ENV_FILE"); fi
  if [ -f "$COMPOSE_FILE" ]; then mv "$COMPOSE_FILE" "${COMPOSE_FILE}.bak-$ts"; rollback+=("${COMPOSE_FILE}.bak-$ts|$COMPOSE_FILE"); fi
  local d
  for d in downloads kvrocks-data redis-data; do
    if [ -d "$DATA_ROOT/$d" ]; then
      mv "$DATA_ROOT/$d" "$DATA_ROOT/$d.bak-$ts"
      rollback+=("$DATA_ROOT/$d.bak-$ts|$DATA_ROOT/$d")
    fi
  done

  local ok=1
  [ -f "$stage/.env" ] && cp -a "$stage/.env" "$ENV_FILE" || ok=0
  [ -f "$stage/docker-compose.yml" ] && cp -a "$stage/docker-compose.yml" "$COMPOSE_FILE" || ok=0
  for d in downloads kvrocks-data redis-data; do
    [ -d "$stage/$d" ] && cp -a "$stage/$d" "$DATA_ROOT/$d"
  done
  rm -rf "$stage"

  if [ "$ok" = 1 ] && [ -f "$ENV_FILE" ]; then
    info "恢复完成, 旧数据已另存为 .bak-$ts"
    dc up -d && info "容器已重启"
  else
    # 恢复失败必须回滚, 不能让容器以空数据目录启动
    for pair in "${rollback[@]}"; do
      src="${pair%%|*}"; dst="${pair#*|}"
      [ -e "$src" ] && mv "$src" "$dst"
    done
    dc up -d
    err "恢复失败(备份包内容不完整), 已回滚原数据"
    return 1
  fi
}

# ---------- 11) 存储模式 ----------
do_storage(){
  [ -f "$ENV_FILE" ] || { err "尚未安装, 请先选 1) 安装 / 更新"; return 1; }
  local cur; cur=$(get_storage)
  echo "当前存储模式: $cur"
  echo "  1) localstorage   2) kvrocks   3) redis   4) upstash"
  echo -e "${C_Y}警告: 各模式数据不互通, 切换不会迁移数据, 旧数据目录保留但不挂载${C_0}"
  read -rp "选择新模式 [回车取消]: " s
  [ -z "$s" ] && { info "已取消"; return 0; }
  case "$s" in
    1) s=localstorage ;; 2) s=kvrocks ;; 3) s=redis ;; 4) s=upstash ;;
    *) err "无效选择"; return 1 ;;
  esac
  [ "$s" = "$cur" ] && { warn "模式未变化"; return 0; }
  read -rp "输入 YES 确认切换: " c
  [ "$c" = "YES" ] || { info "已取消"; return 0; }

  local u upurl uptoken
  if [ "$s" != localstorage ]; then
    read -rp "管理员账号 [默认 admin]: " u
    u=${u:-admin}
  fi
  if [ "$s" = upstash ]; then
    read -rp "Upstash HTTPS ENDPOINT: " upurl
    read -rp "Upstash TOKEN: " uptoken
  fi
  set_cfg STORAGE_TYPE "$s"
  [ "$s" != localstorage ] && set_cfg USERNAME "$u"
  [ "$s" = upstash ] && { set_cfg UPSTASH_URL "$upurl"; set_cfg UPSTASH_TOKEN "$uptoken"; }
  gen_compose
  case "$s" in
    kvrocks) docker pull "$KVROCKS_IMAGE" || warn "kvrocks 镜像拉取失败"; ensure_kvrocks_conf ;;
    redis)   docker pull "$REDIS_IMAGE"   || warn "redis 镜像拉取失败" ;;
  esac
  dc up -d --force-recreate && info "存储模式已切换为 $s"
  info "localstorage 模式下配置存在浏览器 localStorage, 需重新配置播放源"
}

# ---------- 12) 卸载 ----------
do_uninstall(){
  warn "将停止并移除 decotv compose 项目"
  read -rp "输入 YES 确认: " c
  [ "$c" = "YES" ] || { info "已取消"; return 0; }
  dc down 2>/dev/null || true
  read -rp "删除镜像 $IMAGE ? [y/N]: " a
  case ${a:-N} in
    [Yy]*) docker rmi "$IMAGE" 2>/dev/null || true ;;
  esac
  case "$(get_storage)" in
    kvrocks)
      read -rp "删除 kvrocks 镜像 $KVROCKS_IMAGE ? [y/N]: " a
      case ${a:-N} in [Yy]*) docker rmi "$KVROCKS_IMAGE" 2>/dev/null || true ;; esac ;;
    redis)
      read -rp "删除 redis 镜像 $REDIS_IMAGE ? [y/N]: " a
      case ${a:-N} in [Yy]*) docker rmi "$REDIS_IMAGE" 2>/dev/null || true ;; esac ;;
  esac
  read -rp "删除数据目录 $DATA_ROOT ? [y/N]: " a
  case ${a:-N} in
    [Yy]*) read -rp "数据将不可恢复, 再输入 DELETE 二次确认: " c2
           [ "$c2" = "DELETE" ] && rm -rf "$DATA_ROOT" && info "数据已删除" || info "数据保留" ;;
    *) info "数据保留在 $DATA_ROOT" ;;
  esac
  read -rp "删除管理脚本 $BASE_DIR 与 $BIN ? [y/N]: " a
  case ${a:-N} in
    [Yy]*) rm -rf "$BASE_DIR"; rm -f "$BIN"; info "已卸载管理脚本, 菜单退出"; exit 0 ;;
  esac
  info "卸载完成"
}

# ---------- 菜单 ----------
show_menu(){
  clear
  local st port
  st=$(container_status); port=$(get_port)
  echo -e "${C_C}========== DecoTV 管理菜单 ==========${C_0}"
  if [ "$st" = "running" ]; then
    echo -e " 状态 ${C_G}运行中${C_0}   端口 127.0.0.1:${port}   存储 $(get_storage)"
  elif [ "$st" = "not-found" ]; then
    echo -e " 状态 ${C_Y}未安装${C_0}   选 1 开始安装"
  elif [ "$st" = "exited" ] || [ "$st" = "stopped" ]; then
    echo -e " 状态 ${C_R}已停止${C_0}   选 4 启动"
  else
    echo -e " 状态 ${C_R}${st}${C_0}"
  fi
  echo -e "${C_C}=====================================${C_0}"
  echo -e " ${C_C}[ 服务 ]${C_0}"
  echo "   1) 安装 / 更新"
  echo "   2) 状态"
  echo "   3) 启动"
  echo "   4) 停止"
  echo "   5) 重启"
  echo "   6) 查看日志"
  echo -e " ${C_C}[ 配置 ]${C_0}"
  echo "   7) 更改端口"
  echo "   8) 修改管理员密码"
  echo "   9) 存储模式设置"
  echo -e " ${C_C}[ 数据 ]${C_0}"
  echo "  10) 备份数据"
  echo "  11) 恢复数据"
  echo -e " ${C_C}[ 其他 ]${C_0}"
  echo "  12) 卸载"
  echo "   0) 退出"
  echo -e "${C_C}=====================================${C_0}"
}

case_main(){
  case "${1:-}" in
    1|install)  do_install ;;
    2|status)   do_status ;;
    3|start)    dc up -d && info "已启动" ;;
    4|stop)     dc stop && info "已停止" ;;
    5|restart)  dc restart && info "已重启" ;;
    6|logs)     dc logs -f --tail 200 ;;
    7|port)     do_change_port ;;
    8|passwd)   do_passwd ;;
    9|storage)  do_storage ;;
    10|backup)   do_backup ;;
    11|restore)  do_restore ;;
    12|uninstall) do_uninstall ;;
    0|exit)     exit 0 ;;
    *) err "未知命令: ${1:-} (可用: install|status|start|stop|restart|logs|backup|restore|storage|passwd|port|uninstall 或编号 1-12)"; return 1 ;;
  esac
}

# ---- 顶层逻辑仅在直接执行时生效 (source 时跳过, 便于函数测试) ----
if [[ "${BASH_SOURCE[0]}" == "${0:-}" ]]; then
  if [ "$(id -u)" -ne 0 ]; then
    err "请用 root 运行 (sudo decotv)"
    exit 1
  fi
  if [ -n "${1:-}" ] && [ "${1:-}" != "menu" ]; then
    case_main "${1:-}"
    exit $?
  fi
  while true; do
    show_menu
    read -rp "请选择: " c || exit 0
    case_main "$c"
    [ "$c" = "0" ] && break
    read -rp "回车返回菜单..." _ || exit 0
  done
fi
