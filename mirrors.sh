#!/usr/bin/env bash
# ============================================================
# APT 镜像测速 + 自动写入 + 失败自动回滚
# 支持: Ubuntu / Debian
#       amd64 走 /ubuntu/，arm64 等走 /ubuntu-ports/（自动判断）
#       传统 sources.list 与 DEB822 (.sources) 自动适配
# 依赖: curl、awk、dpkg
# 用法: sudo bash apt-mirror-speedtest-and-apply.sh
# ============================================================
set -uo pipefail

# ---------- 待测镜像 ----------
MIRRORS=(
    mirrors.aliyun.com
    mirrors.tuna.tsinghua.edu.cn
    mirrors.ustc.edu.cn
    mirrors.cloud.tencent.com
    repo.huaweicloud.com
)

BACKUP_SUFFIX=".bak.$(date +%Y%m%d%H%M%S)"
ROLLBACK_ITEMS=()   # 每项格式: "原文件路径|备份路径"（备份为空表示原本不存在）

green()  { echo -e "\033[32m[OK]\033[0m $*"; }
yellow() { echo -e "\033[33m[WARN]\033[0m $*"; }
red()    { echo -e "\033[31m[ERROR]\033[0m $*"; }

# ---------- 前置检查 ----------
[[ $EUID -eq 0 ]] || { red "请使用 root 或 sudo 运行。"; exit 1; }
command -v curl >/dev/null 2>&1 || { red "未找到 curl。"; exit 1; }
[[ -f /etc/os-release ]] || { red "未找到 /etc/os-release。"; exit 1; }
. /etc/os-release

DISTRO_ID="${ID,,}"
CODENAME="${VERSION_CODENAME:-}"
[[ -n "$CODENAME" ]] || { red "无法确定 VERSION_CODENAME。"; exit 1; }
[[ "$DISTRO_ID" == "ubuntu" || "$DISTRO_ID" == "debian" ]] \
    || { red "仅支持 Ubuntu / Debian，当前: ${DISTRO_ID}"; exit 1; }

# ---------- 架构判断 ----------
ARCH=$(dpkg --print-architecture 2>/dev/null || echo "amd64")
if [[ "$DISTRO_ID" == "ubuntu" ]]; then
    case "$ARCH" in
        arm64|armhf|ppc64el|s390x) UBUNTU_BASE="/ubuntu-ports/" ;;
        *)                         UBUNTU_BASE="/ubuntu/" ;;
    esac
    TEST_BASE="$UBUNTU_BASE"
else
    TEST_BASE="/debian/"
fi
TEST_PATH="${TEST_BASE}dists/${CODENAME}/Release"

green "系统: ${PRETTY_NAME} (${DISTRO_ID} / ${CODENAME} / ${ARCH})"
green "测速/写入路径前缀: ${TEST_BASE}"

# ============================================================
# 第一步：测速
# ============================================================
echo
echo "===== 测速中 (下载 Release 元数据) ====="
printf "  %-38s %-5s %10s\n" "镜像" "HTTP" "速度"

FASTEST_HOST=""
FASTEST_KB=0

for host in "${MIRRORS[@]}"; do
    url="https://${host}${TEST_PATH}"
    out=$(curl -4 -sL --max-time 10 -o /dev/null \
          -w '%{http_code} %{speed_download}' "$url" 2>/dev/null || echo "000 0")
    code=${out%% *}
    bytes=${out##* }
    kb=$(awk -v b="${bytes:-0}" 'BEGIN{printf "%d", b/1024}')

    printf "  %-38s %-5s %6s KB/s\n" "$host" "$code" "$kb"

    if [[ "$code" == "200" ]] && (( kb > FASTEST_KB )); then
        FASTEST_KB=$kb
        FASTEST_HOST=$host
    fi
done

echo "----------------------------------------"
if [[ -z "$FASTEST_HOST" ]]; then
    red "所有镜像测速失败 (HTTP 非 200)，未做任何修改。"
    exit 1
fi
MIRROR_HOST="$FASTEST_HOST"
green "最快镜像: https://${MIRROR_HOST}  (${FASTEST_KB} KB/s)"

# ============================================================
# 第二步：源配置生成器
# ============================================================
gen_ubuntu_classic() {
    cat <<EOF
deb https://${MIRROR_HOST}${UBUNTU_BASE} ${CODENAME} main restricted universe multiverse
deb https://${MIRROR_HOST}${UBUNTU_BASE} ${CODENAME}-updates main restricted universe multiverse
deb https://${MIRROR_HOST}${UBUNTU_BASE} ${CODENAME}-backports main restricted universe multiverse
deb https://${MIRROR_HOST}${UBUNTU_BASE} ${CODENAME}-security main restricted universe multiverse
EOF
}

gen_ubuntu_deb822() {
    cat <<EOF
Types: deb
URIs: https://${MIRROR_HOST}${UBUNTU_BASE}
Suites: ${CODENAME} ${CODENAME}-updates ${CODENAME}-backports ${CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
}

gen_debian_classic() {
    cat <<EOF
deb https://${MIRROR_HOST}/debian/ ${CODENAME} main contrib non-free non-free-firmware
deb https://${MIRROR_HOST}/debian/ ${CODENAME}-updates main contrib non-free non-free-firmware
deb https://${MIRROR_HOST}/debian/ ${CODENAME}-backports main contrib non-free non-free-firmware
deb https://${MIRROR_HOST}/debian-security ${CODENAME}-security main contrib non-free non-free-firmware
EOF
}

gen_debian_deb822() {
    cat <<EOF
Types: deb
URIs: https://${MIRROR_HOST}/debian/
Suites: ${CODENAME} ${CODENAME}-updates ${CODENAME}-backports
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: https://${MIRROR_HOST}/debian-security
Suites: ${CODENAME}-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
}

# ============================================================
# 第三步：备份跟踪 + 回滚
# ============================================================
backup_and_track() {
    local f="$1"
    if [[ -f "$f" ]]; then
        local bak="${f}${BACKUP_SUFFIX}"
        cp -a "$f" "$bak"
        ROLLBACK_ITEMS+=("${f}|${bak}")
        green "已备份: ${f} -> ${bak}"
    else
        ROLLBACK_ITEMS+=("${f}|")
    fi
}

do_rollback() {
    yellow "开始自动回滚 ..."
    local item orig bak
    for item in "${ROLLBACK_ITEMS[@]}"; do
        orig="${item%%|*}"
        bak="${item##*|}"
        if [[ -n "$bak" && -f "$bak" ]]; then
            cp -a "$bak" "$orig"
            echo "  已恢复: $orig"
        else
            rm -f "$orig"
            echo "  已删除新建文件: $orig"
        fi
    done
}

# ============================================================
# 第四步：写入
# ============================================================
echo
echo "===== 写入镜像源 ====="

if [[ "$DISTRO_ID" == "ubuntu" ]]; then
    DEB822_FILE="/etc/apt/sources.list.d/ubuntu.sources"
    CLASSIC_FILE="/etc/apt/sources.list"

    if [[ -f "$DEB822_FILE" ]] && grep -q '^Types:' "$DEB822_FILE" 2>/dev/null; then
        yellow "格式: DEB822 ($DEB822_FILE)"
        backup_and_track "$DEB822_FILE"
        gen_ubuntu_deb822 > "$DEB822_FILE"
        # 传统文件若存在且非空，禁用避免重复源
        if [[ -f "$CLASSIC_FILE" ]] && grep -qE '^[[:space:]]*deb ' "$CLASSIC_FILE" 2>/dev/null; then
            yellow "检测到非空 $CLASSIC_FILE，备份后清空以避免重复源"
            backup_and_track "$CLASSIC_FILE"
            : > "$CLASSIC_FILE"
        fi
    else
        yellow "格式: 传统 ($CLASSIC_FILE)"
        backup_and_track "$CLASSIC_FILE"
        gen_ubuntu_classic > "$CLASSIC_FILE"
        if [[ -f "$DEB822_FILE" ]]; then
            yellow "检测到 $DEB822_FILE，备份后删除以避免重复源"
            backup_and_track "$DEB822_FILE"
            rm -f "$DEB822_FILE"
        fi
    fi
else
    DEB822_FILE="/etc/apt/sources.list.d/debian.sources"
    CLASSIC_FILE="/etc/apt/sources.list"

    if [[ -f "$DEB822_FILE" ]] && grep -q '^Types:' "$DEB822_FILE" 2>/dev/null; then
        yellow "格式: DEB822 ($DEB822_FILE)"
        backup_and_track "$DEB822_FILE"
        gen_debian_deb822 > "$DEB822_FILE"
        if [[ -f "$CLASSIC_FILE" ]] && grep -qE '^[[:space:]]*deb ' "$CLASSIC_FILE" 2>/dev/null; then
            yellow "检测到非空 $CLASSIC_FILE，备份后清空以避免重复源"
            backup_and_track "$CLASSIC_FILE"
            : > "$CLASSIC_FILE"
        fi
    else
        yellow "格式: 传统 ($CLASSIC_FILE)"
        backup_and_track "$CLASSIC_FILE"
        gen_debian_classic > "$CLASSIC_FILE"
        if [[ -f "$DEB822_FILE" ]]; then
            yellow "检测到 $DEB822_FILE，备份后删除以避免重复源"
            backup_and_track "$DEB822_FILE"
            rm -f "$DEB822_FILE"
        fi
    fi
fi

green "已写入: https://${MIRROR_HOST}${TEST_BASE}"

# ============================================================
# 第五步：验证（失败自动回滚）
# ============================================================
echo
echo "===== 执行 apt update 验证 ====="
if apt-get update -qq; then
    green "apt update 成功，镜像源已生效。"
    echo
    yellow "如需手动回滚，可使用以下备份文件（后缀 ${BACKUP_SUFFIX}）："
    for item in "${ROLLBACK_ITEMS[@]}"; do
        bak="${item##*|}"
        [[ -n "$bak" && -f "$bak" ]] && echo "  ${item%%|*}  ←  ${bak}"
    done
else
    red "apt update 失败，触发自动回滚 ..."
    do_rollback
    echo
    red "已回滚到修改前状态。请检查网络、架构与镜像路径是否匹配。"
    exit 1
fi
