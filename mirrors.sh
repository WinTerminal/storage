#!/usr/bin/env bash
set -euo pipefail

# ---------- 待测镜像列表（主机名） ----------
MIRRORS=(
    "mirrors.aliyun.com"
    "mirrors.tuna.tsinghua.edu.cn"
    "mirrors.ustc.edu.cn"
    "mirrors.cloud.tencent.com"
    "repo.huaweicloud.com"
)

# ---------- 自动识别发行版与测试路径 ----------
. /etc/os-release
DISTRO_ID="${ID,,}"
CODENAME="${VERSION_CODENAME:-stable}"

case "$DISTRO_ID" in
    ubuntu)   TEST_PATH="/ubuntu/dists/${CODENAME}/Release" ;;
    debian)   TEST_PATH="/debian/dists/${CODENAME}/Release"   ;;
    *)        echo "仅支持 Ubuntu / Debian"; exit 1           ;;
esac

# ---------- 测速函数：返回 KB/s 数值（越高越好） ----------
measure_speed() {
    local host="$1"
    local url="https://${host}${TEST_PATH}"
    # 使用 wget 静默下载，从输出中提取速度
    local out
    out=$(wget --timeout=6 --tries=1 -O /dev/null "$url" 2>&1 | grep -oE '[0-9.]+[[:space:]]*[KM]B/s' | tail -1 || true)
    [[ -z "$out" ]] && { echo "0"; return; }

    # 统一换算为 KB/s 数值便于比较
    local num unit
    num=$(echo "$out" | grep -oE '[0-9.]+')
    unit=$(echo "$out" | grep -oE '[KM]B/s')
    if [[ "$unit" == "MB/s" ]]; then
        echo "$num * 1024" | bc -l | cut -d. -f1
    else
        echo "${num%.*}"
    fi
}

# ---------- 主循环 ----------
declare -A RESULTS
echo "正在测速 (${DISTRO_ID} / ${CODENAME}) ..."
for host in "${MIRRORS[@]}"; do
    speed=$(measure_speed "$host")
    RESULTS["$host"]=$speed
    printf "  %-40s %8s KB/s\n" "$host" "$speed"
done

# ---------- 排序并输出最快镜像 ----------
FASTEST_HOST=""
FASTEST_SPEED=0
for host in "${!RESULTS[@]}"; do
    s=${RESULTS[$host]}
    if (( s > FASTEST_SPEED )); then
        FASTEST_SPEED=$s
        FASTEST_HOST=$host
    fi
done

echo "----------------------------------------"
if [[ -n "$FASTEST_HOST" && "$FASTEST_SPEED" -gt 0 ]]; then
    echo "最快镜像: https://${FASTEST_HOST} (${FASTEST_SPEED} KB/s)"
    # 你可以在此处将 FASTEST_HOST 输出或传递给换源脚本
    # echo "$FASTEST_HOST" > /tmp/fastest_mirror.txt
else
    echo "所有镜像测速失败，请检查网络。"
    exit 1
fi
