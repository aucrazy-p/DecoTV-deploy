#!/usr/bin/env bash
# ============================================================
# DecoTV 一键安装入口 (aucrazy-p/DecoTV-deploy)
# 上游项目: https://github.com/Decohererk/DecoTV
# 用法: curl -fsSL https://raw.githubusercontent.com/aucrazy-p/DecoTV-deploy/main/install.sh | bash
# 或带自定义下载源: ... | bash -s -- https://your-mirror/decotv.sh
# ============================================================
set -e

REPO="aucrazy-p/DecoTV-deploy"
BRANCH="main"
BASE_DIR="/opt/decotv-deploy"
BIN="/usr/local/bin/decotv"

info(){ echo -e "\033[32m[INFO]\033[0m $*"; }
err(){ echo -e "\033[31m[ERR ]\033[0m $*"; }

[ "$(id -u)" -eq 0 ] || { err "请用 root 运行"; exit 1; }

# ---- docker 检测 ----
if ! command -v docker >/dev/null 2>&1; then
  err "未检测到 docker"
  if [ -t 0 ]; then
    read -rp "是否自动安装 docker (get.docker.com)? [Y/n]: " a
    case ${a:-Y} in
      [Yy]*) curl -fsSL https://get.docker.com | sh || { err "docker 安装失败, 请手动安装后重跑"; exit 1; } ;;
      *) exit 1 ;;
    esac
  else
    err "请先手动安装 docker 后重跑: curl -fsSL https://get.docker.com | sh"
    exit 1
  fi
fi
info "docker: $(docker --version)"

# ---- compose 检测 ----
if docker compose version >/dev/null 2>&1; then
  info "compose: $(docker compose version --short)"
elif command -v docker-compose >/dev/null 2>&1; then
  info "compose: docker-compose v1"
else
  err "未检测到 docker compose 插件, 请安装 docker-compose-plugin 后重跑"
  exit 1
fi

# ---- 下载 decotv.sh (多源回退, 下载后语法校验) ----
mkdir -p "$BASE_DIR"
TMP="$BASE_DIR/.decotv.sh.tmp"
CUSTOM="${1:-}"
URLS=(
  "https://raw.githubusercontent.com/${REPO}/${BRANCH}/decotv.sh"
  "https://cdn.jsdelivr.net/gh/${REPO}@${BRANCH}/decotv.sh"
)
[ -n "$CUSTOM" ] && URLS=("$CUSTOM" "${URLS[@]}")

ok=""
for u in "${URLS[@]}"; do
  info "尝试下载: $u"
  # --connect-timeout 5: raw 在国内不通时快速失败切下一个源; [ -s ] 防空文件落位
  if curl -fsSL --connect-timeout 5 --max-time 30 "$u" -o "$TMP" && [ -s "$TMP" ] && bash -n "$TMP" 2>/dev/null; then
    ok="$u"
    break
  fi
done
[ -n "$ok" ] || { err "所有下载源均失败, 请检查网络或用参数指定源: install.sh <url>"; exit 1; }

mv "$TMP" "$BASE_DIR/decotv.sh"
chmod +x "$BASE_DIR/decotv.sh"
ln -sf "$BASE_DIR/decotv.sh" "$BIN"
info "脚本已更新: $BASE_DIR/decotv.sh (来源: $ok)"

echo ""
echo -e "\033[36m================== 安装完成 ==================\033[0m"
echo -e " 脚本位置 : $BASE_DIR/decotv.sh"
echo -e " 管理命令 : \033[32mdecotv\033[0m (等价: bash $BASE_DIR/decotv.sh)"
echo -e " 下一步   : 运行 \033[32mdecotv\033[0m 进入菜单, 选 1) 安装 / 更新"
echo -e " 说明     : 首次安装询问端口 / 存储模式 / 管理员密码, 完成后打印访问地址与反代要点"
echo -e "\033[36m==============================================\033[0m"
