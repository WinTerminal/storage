#!/usr/bin/env bash
# ============================================================
# APT 镜像测速 + 自动写入 一体化脚本
# 支持: Ubuntu / Debian
#       传统 sources.list 与 DEB822 (ubuntu.sources / debian.sources)
# 依赖: curl (必需)、awk (标准工具)
# 用法: sudo bash apt-mirror-speedtest-and-apply.sh
# ============================================================
set -uo pipefail   # 注意：不用 -e，测速失败需自行处理

# ---------- 待测镜像（主机名） ----------
MIRRORS=(
    mirrors.aliyun.com
    mirrors.tuna.tsinghua.edu.cn
    mirrors.ustc.edu.cn
    mirrors.cloud.tencent.com
    repo.huaweicloud.com
)

BACKUP_SUFFIX=".bak.$(date +%Y%m%d%H%M%S)"

green()  { echo -e "\033[32m[OK]\033[0m $*"; }
yellow() { echo -e "\033[33m[WARN]\033[0m $*"; }
red()    { echo -e "\033[31m[ERROR]\033[0m $*"; }

# ---------- 前置检查 ----------
if [[ $EUID -ne 0 ]]; then
    red "请使用 root 或 sudo 运行。"
    exit 1
fi
command -v curl >/dev/null 2>&1 || { red "未找到 curl，无法测速。"; exit 1; }

if [[ ! -f /etc/os-release ]]; then
    red "未找到 /etc/os-release，不支持的系统。"
    exit 1
fi
. /etc/os-release
DISTRO_ID="${ID,,}"
CODENAME="${VERSION_CODENAME:-}"
if [[ -z "$CODENAME" ]]; then
    red "无法确定 VERSION_CODENAME。"
    exit 1
fi
case "$DISTRO_ID" in
    ubuntu) TEST_PATH="/ubuntu/dists/${CODENAME}/Release" ;;
    debian) TEST_PATH="/debian/dists/${CODENAME}/Release" ;;
    *)      red "仅支持 Ubuntu / Debian，当前: ${DISTRO_ID}"; exit 1 ;;
esac

green "系统: ${PRETTY_NAME} (${DISTRO_ID} / ${CODENAME})"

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
    # -4 强制 IPv4；-o /dev/null 丢内容；-w 输出 http_code 和 平均速度(B/s)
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
green "最快镜像: https://${FASTEST_HOST}  (${FASTEST_KB} KB/s)"

# ============================================================
# 第二步：生成源配置
# ============================================================
MIRROR_HOST="$FASTEST_HOST"

gen_ubuntu_classic() {
    cat <<EOF
deb https://${MIRROR_HOST}/ubuntu/ ${CODENAME} main restricted universe multiverse
deb https://${MIRROR_HOST}/ubuntu/ ${CODENAME}-updates main restricted universe multiverse
deb https://${MIRROR_HOST}/ubuntu/ ${CODENAME}-backports main restricted universe multiverse
deb https://${MIRROR_HOST}/ubuntu/ ${CODENAME}-security main restricted universe multiverse
EOF
}

gen_ubuntu_deb822() {
    cat <<EOF
Types: deb
URIs: https://${MIRROR_HOST}/ubuntu/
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

backup_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        cp -a "$f" "${f}${BACKUP_SUFFIX}"
        green "已备份: ${f} -> ${f}${BACKUP_SUFFIX}"
    fi
}

# ============================================================
# 第三步：写入
# ============================================================
echo
echo "===== 写入镜像源 ====="

if [[ "$DISTRO_ID" == "ubuntu" ]]; then
    DEB822_FILE="/etc/apt/sources.list.d/ubuntu.sources"
    CLASSIC_FILE="/etc/apt/sources.list"
    if [[ -f "$DEB822_FILE" ]] && grep -q '^Types:' "$DEB822_FILE" 2>/dev/null; then
        yellow "使用 DEB822 格式: $DEB822_FILE"
        backup_file "$DEB822_FILE"
        gen_ubuntu_deb822 > "$DEB822_FILE"
    else
        yellow "使用传统格式: $CLASSIC_FILE"
        backup_file "$CLASSIC_FILE"
        gen_ubuntu_classic > "$CLASSIC_FILE"
        # Ubuntu 24.04+ 若两者并存会冲突，提示用户
        if [[ -f "$DEB822_FILE" ]]; then
            yellow "检测到 $DEB822_FILE 也存在，为避免重复源，已将其备份并禁用"
            backup_file "$DEB822_FILE"
            mv "$DEB822_FILE" "${DEB822_FILE}.disabled${BACKUP_SUFFIX}"
        fi
    fi
else
    DEB822_FILE="/etc/apt/sources.list.d/debian.sources"
    CLASSIC_FILE="/etc/apt/sources.list"
    if [[ -f "$DEB822_FILE" ]] && grep -q '^Types:' "$DEB822_FILE" 2>/dev/null; then
        yellow "使用 DEB822 格式: $DEB822_FILE"
        backup_file "$DEB822_FILE"
        gen_debian_deb822 > "$DEB822_FILE"
    else
        yellow "使用传统格式: $CLASSIC_FILE"
        backup_file "$CLASSIC_FILE"
        gen_debian_classic > "$CLASSIC_FILE"
        if [[ -f "$DEB822_FILE" ]]; then
            yellow "检测到 $DEB822_FILE 也存在，已备份并禁用"
            backup_file "$DEB822_FILE"
            mv "$DEB822_FILE" "${DEB822_FILE}.disabled${BACKUP_SUFFIX}"
        fi
    fi
fi
green "已写入 https://${MIRROR_HOST}"

# ============================================================
# 第四步：验证
# ============================================================
echo
echo "===== 执行 apt update 验证 ====="
if apt-get update -qq; then
    green "apt update 成功，镜像源已生效。"
else
    red "apt update 失败。"
    yellow "回滚方法：恢复带后缀 ${BACKUP_SUFFIX} 的备份文件。"
    yellow "例如: cp /etc/apt/sources.list${BACKUP_SUFFIX} /etc/apt/sources.list"
    exit 1
fi
