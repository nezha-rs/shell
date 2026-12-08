#!/usr/bin/env bash
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

#=================================================
#   System  : CentOS 6/7, Debian 8+, Ubuntu 16+
#   Desc    : BBR一键加速 + TCP深度调优
#   Version : 2.6.0
#   Author  : Community script
#=================================================

# ────────────────────────── 颜色定义 ──────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;36m'
CYAN='\033[0;96m'
BOLD='\033[1m'
PLAIN='\033[0m'

sh_ver="2.6.0"
SCRIPT_URL="https://raw.githubusercontent.com/nezha-rs/shell/main/bbr.sh"

# ────────────────────────── 通用工具函数 ──────────────────────────
info()    { echo -e "${BLUE}[INFO]${PLAIN}  $*"; }
ok()      { echo -e "${GREEN}[  OK]${PLAIN}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${PLAIN}  $*"; }
error()   { echo -e "${RED}[FAIL]${PLAIN}  $*"; }
die()     { error "$*"; exit 1; }

hr() {
    echo -e "${BLUE}──────────────────────────────────────────────────────${PLAIN}"
}

# ────────────────────────── Root 权限检查 ──────────────────────────
[[ $EUID -ne 0 ]] && die "请使用 root 用户运行此脚本"

# ────────────────────────── curl 自举安装 ──────────────────────────
if ! command -v curl &>/dev/null; then
    warn "未检测到 curl，正在自动安装..."
    if command -v apt-get &>/dev/null; then
        apt-get update -qq && apt-get install -y curl -qq
    elif command -v yum &>/dev/null; then
        yum install -y curl -q
    fi
    command -v curl &>/dev/null || die "curl 安装失败，请手动安装后重试"
    ok "curl 安装完成"
fi

# ────────────────────────── 系统信息检测 ──────────────────────────
if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    OS=$ID
    VER=$VERSION_ID
elif [[ -f /etc/redhat-release ]]; then
    OS="centos"
    VER=$(grep -oE '[0-9]+' /etc/redhat-release | head -1)
else
    die "不支持的操作系统"
fi

ARCH=$(uname -m)
[[ $ARCH == "x86_64" ]] && ARCH_NAME="amd64" || ARCH_NAME=$ARCH

# ────────────────────────── 依赖检查与安装 ──────────────────────────
check_dependencies() {
    hr
    info "检查系统依赖..."

    if [[ "$OS" =~ centos|rhel|fedora ]]; then
        PKG_INSTALL="yum install -y -q"
        DEPS="ca-certificates wget curl"
    elif [[ "$OS" =~ debian|ubuntu ]]; then
        PKG_INSTALL="apt-get install -y -qq"
        DEPS="ca-certificates wget curl"
    else
        warn "未知包管理器，跳过依赖检查"
        return 0
    fi

    local need_install=()
    for dep in $DEPS; do
        local installed=0
        if [[ "$dep" == "ca-certificates" ]]; then
            [[ -f /etc/ssl/certs/ca-certificates.crt || -f /etc/pki/tls/certs/ca-bundle.crt ]] && installed=1
        else
            command -v "$dep" &>/dev/null && installed=1
        fi
        [[ $installed -eq 0 ]] && need_install+=("$dep")
    done

    if [[ ${#need_install[@]} -gt 0 ]]; then
        warn "缺少依赖: ${need_install[*]}，正在安装..."
        if [[ "$OS" =~ debian|ubuntu ]]; then
            apt-get update -qq
            $PKG_INSTALL "${need_install[@]}"
            update-ca-certificates 2>/dev/null
        else
            $PKG_INSTALL "${need_install[@]}"
            update-ca-trust force-enable 2>/dev/null
        fi
        [[ $? -eq 0 ]] && ok "依赖安装完成" || warn "部分依赖安装失败，可能影响运行"
    else
        ok "所有依赖已就绪"
    fi
}

# ────────────────────────── 虚拟化检测 ──────────────────────────
check_virt() {
    hr
    info "检测虚拟化类型..."

    if command -v systemd-detect-virt &>/dev/null; then
        virt_type=$(systemd-detect-virt)
    elif command -v virt-what &>/dev/null; then
        virt_type=$(virt-what | head -1)
    elif grep -q "openvz" /proc/vz/version 2>/dev/null || grep -q "openvz" /proc/cpuinfo 2>/dev/null; then
        virt_type="openvz"
    else
        virt_type="unknown"
    fi

    ok "虚拟化类型: ${BOLD}${virt_type}${PLAIN}"

    if [[ "$virt_type" == "openvz" ]]; then
        echo ""
        echo -e "${RED}  ┌─────────────────────────────────────────────────┐${PLAIN}"
        echo -e "${RED}  │  ⚠  警告：检测到 OpenVZ 虚拟化                  │${PLAIN}"
        echo -e "${RED}  │     OpenVZ 容器无法更换内核，无法启用 BBR        │${PLAIN}"
        echo -e "${RED}  │     建议更换为 KVM / Xen 虚拟化的 VPS            │${PLAIN}"
        echo -e "${RED}  └─────────────────────────────────────────────────┘${PLAIN}"
        echo ""
        read -rp "  是否继续（可能失败）? [y/N]: " continue_openvz
        [[ ! "$continue_openvz" =~ ^[Yy]$ ]] && exit 1
    fi
}

# ────────────────────────── /boot 空间检查 ──────────────────────────
check_boot_space() {
    hr
    info "检查 /boot 分区空间..."
    local boot_available
    boot_available=$(df -m /boot 2>/dev/null | tail -1 | awk '{print $4}')

    if [[ -n "$boot_available" ]]; then
        if [[ $boot_available -lt 100 ]]; then
            warn "/boot 空间不足（可用: ${boot_available}MB），建议清理旧内核后再继续"
            read -rp "  是否继续? [y/N]: " continue_boot
            [[ ! "$continue_boot" =~ ^[Yy]$ ]] && exit 1
        else
            ok "/boot 空间充足（可用: ${boot_available}MB）"
        fi
    fi
}

# ────────────────────────── 网络连通性检查 ──────────────────────────
check_network() {
    hr
    info "检查网络连接..."

    local test_hosts=(
        "https://www.google.com"
        "https://cloudflare.com"
        "https://github.com"
        "https://1.1.1.1"
    )

    for host in "${test_hosts[@]}"; do
        if curl -s --connect-timeout 5 --max-time 8 "$host" > /dev/null 2>&1; then
            ok "网络连接正常（${host}）"
            return 0
        fi
    done

    if ping -c 2 -W 3 8.8.8.8 > /dev/null 2>&1; then
        warn "IP 可达但 HTTPS 访问受限，请检查防火墙/DNS"
        return 0
    fi

    error "网络连接失败，请检查网络配置"
    return 1
}

# ────────────────────────── CentOS EOL 源修复（改用官方 Vault）──────────────────────────
fixCentOSRepo() {
    [[ ! "$OS" =~ centos ]] && return
    [[ "$VER" != "6" && "$VER" != "7" && "$VER" != "8" ]] && return

    hr
    warn "CentOS ${VER} 官方源已停服，切换到官方 Vault 源..."
    mkdir -p /etc/yum.repos.d/backup
    mv /etc/yum.repos.d/CentOS-*.repo /etc/yum.repos.d/backup/ 2>/dev/null

    local vault_base="https://vault.centos.org"

    if [[ "$VER" == "7" ]]; then
        cat > /etc/yum.repos.d/CentOS-Vault.repo <<EOF
[base]
name=CentOS-7-Vault-Base
baseurl=${vault_base}/7.9.2009/os/\$basearch/
gpgcheck=0
enabled=1

[updates]
name=CentOS-7-Vault-Updates
baseurl=${vault_base}/7.9.2009/updates/\$basearch/
gpgcheck=0
enabled=1

[extras]
name=CentOS-7-Vault-Extras
baseurl=${vault_base}/7.9.2009/extras/\$basearch/
gpgcheck=0
enabled=1
EOF
    elif [[ "$VER" == "6" ]]; then
        cat > /etc/yum.repos.d/CentOS-Vault.repo <<EOF
[base]
name=CentOS-6-Vault-Base
baseurl=${vault_base}/6.10/os/\$basearch/
gpgcheck=0
enabled=1

[updates]
name=CentOS-6-Vault-Updates
baseurl=${vault_base}/6.10/updates/\$basearch/
gpgcheck=0
enabled=1
EOF
    elif [[ "$VER" == "8" ]]; then
        cat > /etc/yum.repos.d/CentOS-Vault.repo <<EOF
[baseos]
name=CentOS-8-Vault-BaseOS
baseurl=${vault_base}/8.5.2111/BaseOS/\$basearch/os/
gpgcheck=0
enabled=1

[appstream]
name=CentOS-8-Vault-AppStream
baseurl=${vault_base}/8.5.2111/AppStream/\$basearch/os/
gpgcheck=0
enabled=1

[extras]
name=CentOS-8-Vault-Extras
baseurl=${vault_base}/8.5.2111/extras/\$basearch/os/
gpgcheck=0
enabled=1
EOF
    fi

    yum clean all >/dev/null 2>&1
    ok "CentOS ${VER} Vault 源配置完成（使用官方 vault.centos.org）"
}

# ────────────────────────── BBR 状态检测 ──────────────────────────
check_bbr_status() {
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    [[ "$cc" == "bbr" ]]
}

# ────────────────────────── 内核版本检测 ──────────────────────────
check_kernel_native_bbr() {
    local kver major minor
    kver=$(uname -r | cut -d- -f1)
    major=$(echo "$kver" | cut -d. -f1)
    minor=$(echo "$kver" | cut -d. -f2)

    if [[ $major -gt 5 ]] || [[ $major -eq 5 && $minor -ge 4 ]]; then
        ok "内核 ${kver} 原生支持 BBR（最佳）"
        return 0
    elif [[ $major -eq 4 && $minor -ge 9 ]] || [[ $major -ge 5 ]]; then
        warn "内核 ${kver} 支持 BBR（建议升级到 5.4+）"
        return 0
    else
        error "内核 ${kver} 不支持 BBR，需要升级内核"
        return 1
    fi
}

# ────────────────────────── sysctl 兼容写入（兼容 LXC/容器）──────────────────────────
# 优先用 sysctl -w 逐条写入，避免 sysctl -p 在容器内遇到不支持的参数时中途退出
sysctl_apply_file() {
    local conf_file="$1"
    local failed=0
    local skipped=0

    while IFS= read -r line; do
        # 跳过注释行和空行
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue

        # 提取 key=value（key 去除所有空格，value 仅去除首尾空白，保留中间空格）
        local key value
        key=$(echo "$line" | cut -d= -f1 | tr -d ' ')
        value=$(echo "$line" | cut -d= -f2- | sed 's/^[[:space:]]*//' | sed 's/[[:space:]]*$//')
        [[ -z "$key" || -z "$value" ]] && continue

        # 尝试写入，捕获错误
        local err
        err=$(sysctl -w "${key}=${value}" 2>&1)
        if [[ $? -ne 0 ]]; then
            # 静默跳过不支持的参数（容器内常见）
            warn "跳过不支持的参数: ${key} (${err})"
            (( skipped++ ))
        fi
    done < "$conf_file"

    return 0
}

# ────────────────────────── 启用 BBR ──────────────────────────
enable_bbr() {
    hr
    if check_bbr_status; then
        ok "BBR 已处于启用状态，无需重复操作"
        return 0
    fi

    check_kernel_native_bbr || { warn "请先升级内核再启用 BBR"; return 1; }

    info "正在写入 BBR 配置..."

    cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
# ── BBR 拥塞控制 ──
net.core.default_qdisc         = fq
net.ipv4.tcp_congestion_control = bbr

# ── 发送 / 接收缓冲区 ──
net.core.rmem_max               = 33554432
net.core.wmem_max               = 33554432
net.ipv4.tcp_rmem               = 4096 87380 33554432
net.ipv4.tcp_wmem               = 4096 65536 33554432

# ── 连接队列 ──
net.core.netdev_max_backlog     = 10000
net.ipv4.tcp_max_syn_backlog    = 8192
net.core.somaxconn              = 8192

# ── TCP 快速选项 ──
net.ipv4.tcp_fastopen           = 3
net.ipv4.tcp_slow_start_after_idle = 0
EOF

    # 使用兼容方式逐条写入（兼容 LXC/Docker 等容器环境）
    sysctl_apply_file /etc/sysctl.d/99-bbr.conf

    # 兜底：强制写入最关键的两条
    sysctl -w net.core.default_qdisc=fq 2>/dev/null || true
    sysctl -w net.ipv4.tcp_congestion_control=bbr 2>/dev/null || true

    if check_bbr_status; then
        echo ""
        echo -e "${GREEN}  ┌─────────────────────────────────────────────────┐${PLAIN}"
        echo -e "${GREEN}  │  ✅  BBR 启用成功！网络加速已生效               │${PLAIN}"
        echo -e "${GREEN}  └─────────────────────────────────────────────────┘${PLAIN}"
        echo ""
    else
        echo ""
        error "BBR 启用失败，当前环境可能不支持修改拥塞控制算法"
        echo ""
        echo -e "${YELLOW}  可能原因：${PLAIN}"
        echo "    1. LXC/OpenVZ 容器且宿主机未授予 net_admin 权限"
        echo "    2. 内核未编译 BBR 模块（运行: modprobe tcp_bbr 验证）"
        echo "    3. 容器平台锁定了该参数"
        echo ""
        echo -e "${YELLOW}  手动验证命令：${PLAIN}"
        echo "    modprobe tcp_bbr && echo ok"
        echo "    echo bbr > /proc/sys/net/ipv4/tcp_congestion_control"
        echo "    sysctl net.ipv4.tcp_congestion_control"
        return 1
    fi
}

# ────────────────────────── TCP 深度调优 ──────────────────────────
ensure_nf_conntrack() {
    local control_file="/proc/sys/net/netfilter/nf_conntrack_max"
    local module_load_file="/etc/modules-load.d/99-tcp-tune.conf"

    [[ -e "$control_file" ]] && return 0

    if ! command -v modprobe >/dev/null 2>&1; then
        warn "未找到 modprobe，无法自动加载 nf_conntrack 模块"
        return 0
    fi

    info "检测到 conntrack 参数不可用，尝试加载 nf_conntrack 模块..."
    if ! modprobe nf_conntrack; then
        warn "nf_conntrack 模块加载失败，将跳过不可用的连接追踪参数"
        return 0
    fi

    if [[ -e "$control_file" ]]; then
        if install -d -m 0755 /etc/modules-load.d \
            && { grep -Fxq "nf_conntrack" "$module_load_file" 2>/dev/null \
                || printf 'nf_conntrack\n' >> "$module_load_file"; }; then
            ok "nf_conntrack 已加载，并已配置为开机自动加载"
        else
            warn "nf_conntrack 已加载，但无法配置为开机自动加载"
        fi
    else
        warn "模块已加载，但 conntrack 控制参数仍不可用"
    fi
}

tcp_tune() {
    hr
    info "正在应用 TCP 深度调优..."
    echo ""
    echo -e "${YELLOW}  本操作将优化以下参数：${PLAIN}"
    echo "    • TIME_WAIT 连接回收与复用"
    echo "    • TCP 连接保活 (keepalive)"
    echo "    • MTU 探测 & PMTU"
    echo "    • 本地端口范围扩展"
    echo "    • SYN Cookie 防 SYN Flood"
    echo "    • 连接追踪表 (nf_conntrack)"
    echo "    • 文件描述符上限"
    if [[ "${1:-}" != "--yes" ]]; then
        echo ""
        read -rp "  确认写入? [y/N]: " confirm_tune
        [[ ! "$confirm_tune" =~ ^[Yy]$ ]] && { warn "已取消"; return 1; }
    fi

    cat > /etc/sysctl.d/99-tcp-tune.conf <<'EOF'
# ════════════════════════════════════════════
#   TCP 深度调优
# ════════════════════════════════════════════

# ── TIME_WAIT ──────────────────────────────
# 加快 TIME_WAIT 回收（仅在 NAT 环境关闭）
net.ipv4.tcp_tw_reuse           = 1
# TIME_WAIT 最大数量，超出直接丢弃
net.ipv4.tcp_max_tw_buckets     = 20000

# ── 连接保活 ───────────────────────────────
# 空闲 60s 后开始发送 keepalive 探测包
net.ipv4.tcp_keepalive_time     = 60
# 探测间隔 10s
net.ipv4.tcp_keepalive_intvl    = 10
# 最多探测 6 次无响应则断开
net.ipv4.tcp_keepalive_probes   = 6

# ── SYN 握手 ───────────────────────────────
# SYN Cookie 防 SYN Flood
net.ipv4.tcp_syncookies         = 1
# SYN 重试次数
net.ipv4.tcp_syn_retries        = 3
net.ipv4.tcp_synack_retries     = 3
# SYN 等待队列
net.ipv4.tcp_max_syn_backlog    = 8192
net.core.somaxconn              = 8192

# ── 端口范围 ───────────────────────────────
net.ipv4.ip_local_port_range    = 1024 65535

# ── MTU 探测（推荐开启，减少分片）──────────
net.ipv4.tcp_mtu_probing        = 1

# ── 内存与缓冲区 ───────────────────────────
net.core.rmem_default           = 262144
net.core.wmem_default           = 262144
net.core.rmem_max               = 33554432
net.core.wmem_max               = 33554432
net.ipv4.tcp_rmem               = 4096 87380 33554432
net.ipv4.tcp_wmem               = 4096 65536 33554432
net.ipv4.tcp_mem                = 786432 1048576 26777216

# ── 连接队列/网卡接收队列 ──────────────────
net.core.netdev_max_backlog     = 10000

# ── TCP 选项 ───────────────────────────────
# 启用 TCP Fast Open
net.ipv4.tcp_fastopen           = 3
# 关闭空闲后慢启动（提升长肥管道性能）
net.ipv4.tcp_slow_start_after_idle = 0
# 选择性确认（提升丢包恢复效率）
net.ipv4.tcp_sack               = 1
# 时间戳（配合 tw_reuse 使用）
net.ipv4.tcp_timestamps         = 1
# 窗口扩展（大带宽必备）
net.ipv4.tcp_window_scaling     = 1
# 有序 ACK
net.ipv4.tcp_no_metrics_save    = 1

# ── 连接追踪表（如有 nf_conntrack 模块）──────
net.netfilter.nf_conntrack_max              = 1000000
net.netfilter.nf_conntrack_tcp_timeout_established = 7200

# ── 文件描述符 ─────────────────────────────
fs.nr_open                      = 100000000
fs.file-max                     = 100000000
EOF

    # 缺少 conntrack 控制项时尝试加载模块，再逐条应用 sysctl 配置。
    ensure_nf_conntrack
    sysctl_apply_file /etc/sysctl.d/99-tcp-tune.conf

    # 提升系统文件描述符限制（持久化）
    if ! grep -q "# tcp-tune" /etc/security/limits.conf 2>/dev/null; then
        cat >> /etc/security/limits.conf <<'EOF'

# tcp-tune: 提升文件描述符限制
* soft nofile 100000000
* hard nofile 100000000
root soft nofile 100000000
root hard nofile 100000000
EOF
    fi

    echo ""
    echo -e "${GREEN}  ┌─────────────────────────────────────────────────┐${PLAIN}"
    echo -e "${GREEN}  │  ✅  TCP 调优配置已写入                         │${PLAIN}"
    echo -e "${GREEN}  │     配置文件: /etc/sysctl.d/99-tcp-tune.conf    │${PLAIN}"
    echo -e "${GREEN}  │     无需重启，参数立即生效                       │${PLAIN}"
    echo -e "${GREEN}  └─────────────────────────────────────────────────┘${PLAIN}"
    echo ""
}

# ────────────────────────── 集成配置：Swap 与 MiaoSpeed ──────────────────────────
# Swap 来源：https://raw.githubusercontent.com/nezha-rs/debian12-interactive-swap/main/setup-swap.sh
# MiaoSpeed 来源：https://raw.githubusercontent.com/nezha-rs/miaospeed-debian12-deploy/main/deploy_miaospeed.sh
run_integrated_swap_setup() {
    bash <(
        cat <<'SWAP_SETUP_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail

SWAPFILE="/swapfile"

fail() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

[[ $EUID -eq 0 ]] || fail '请使用 root 运行'

for command_name in swapon swapoff mkswap findmnt awk df du free; do
    command -v "$command_name" >/dev/null 2>&1 || fail "缺少命令：$command_name"
done

if [[ ! -t 0 ]]; then
    fail '此步骤需要在交互式终端中运行'
fi

printf 'Debian 12 Swap 配置\n'
printf '当前内存与 Swap 状态：\n'
free -h
printf '\n'

while true; do
    read -r -p '请输入要分配的 Swap 大小（GB，正整数）：' SWAP_GB
    if [[ "$SWAP_GB" =~ ^[1-9][0-9]*$ ]] && (( SWAP_GB <= 1024 )); then
        break
    fi
    printf '请输入 1 到 1024 之间的整数。\n'
done

swap_active=0
if swapon --noheadings --show=NAME | awk -v path="$SWAPFILE" '$1 == path { found=1 } END { exit !found }'; then
    swap_active=1
fi

swap_exists=0
if [[ -e "$SWAPFILE" || -L "$SWAPFILE" ]]; then
    [[ ! -L "$SWAPFILE" && -f "$SWAPFILE" ]] || fail "$SWAPFILE 必须是普通文件，脚本不会替换目录或符号链接"
    swap_exists=1
fi

(( swap_active == 0 || swap_exists == 1 )) || fail "Swap 已启用，但找不到文件：$SWAPFILE"

reclaim_kb=0
if (( swap_exists )); then
    reclaim_kb="$(du -sk -- "$SWAPFILE" | awk '{ print $1 }')"
fi

available_kb="$(df -Pk / | awk 'NR == 2 { print $4 }')"
needed_kb=$((SWAP_GB * 1024 * 1024))
(( available_kb + reclaim_kb >= needed_kb )) || fail "根分区空间不足，需要约 ${SWAP_GB}GB 可用空间"

filesystem_type="$(findmnt -no FSTYPE --target /)"
if [[ "$filesystem_type" == btrfs ]]; then
    command -v btrfs >/dev/null 2>&1 || fail '根分区是 Btrfs，但找不到 btrfs 命令（请安装 btrfs-progs）'
else
    command -v fallocate >/dev/null 2>&1 || fail '缺少 fallocate 命令'
fi

if (( swap_exists )); then
    printf '\n检测到已有 %s' "$SWAPFILE"
    if (( swap_active )); then
        printf '，当前已启用'
    else
        printf '，当前未启用'
    fi
    printf '。确认后将替换为 %sGB。\n' "$SWAP_GB"
else
    printf '\n将创建 %sGB Swap 文件：%s\n' "$SWAP_GB" "$SWAPFILE"
fi

read -r -p '确认继续？[y/N] ' confirmation
case "${confirmation,,}" in
    y|yes) ;;
    *) printf '已取消。\n'; exit 0 ;;
esac

if (( swap_active )); then
    swapoff "$SWAPFILE"
fi
if (( swap_exists )); then
    rm -f -- "$SWAPFILE"
fi

created_file=1
cleanup() {
    status=$?
    trap - EXIT
    if (( status != 0 )) && (( created_file == 1 )); then
        swapoff "$SWAPFILE" >/dev/null 2>&1 || true
        rm -f -- "$SWAPFILE"
    fi
    exit "$status"
}
trap cleanup EXIT

if [[ "$filesystem_type" == btrfs ]]; then
    btrfs filesystem mkswapfile --size "${SWAP_GB}G" "$SWAPFILE"
else
    fallocate -l "${SWAP_GB}G" "$SWAPFILE"
fi
chmod 600 "$SWAPFILE"
mkswap "$SWAPFILE" >/dev/null
swapon "$SWAPFILE"

if ! awk -v path="$SWAPFILE" '$1 == path { found=1 } END { exit !found }' /etc/fstab; then
    printf '%s none swap sw 0 0\n' "$SWAPFILE" >> /etc/fstab
fi

created_file=0
trap - EXIT
printf '\nSwap 已创建并启用，重启后会自动启用。\n'
swapon --show
free -h
SWAP_SETUP_SCRIPT
    )
}

run_integrated_miaospeed_deploy() {
    bash <(
        cat <<'MIAOSPEED_DEPLOY_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail

readonly REPO="AirportR/miaospeed"
readonly GITHUB_API="https://api.github.com/repos/${REPO}/releases/latest"
readonly SERVICE_NAME="miaospeed"
readonly INSTALL_DIR="/usr/local/lib/miaospeed"
readonly STATE_DIR="/var/lib/miaospeed"
readonly CONFIG_DIR="/etc/miaospeed"
readonly CONFIG_FILE="${CONFIG_DIR}/miaospeed.env"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
WORK_DIR=""

log() {
    printf '[miaospeed] %s\n' "$*"
}

die() {
    printf '[miaospeed] 错误: %s\n' "$*" >&2
    exit 1
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die '请使用 root 运行'
}

check_os() {
    [[ -r /etc/os-release ]] || die '找不到 /etc/os-release，无法识别操作系统'

    . /etc/os-release
    [[ "${ID:-}" == 'debian' ]] || die "此脚本面向 Debian，当前系统为 ${ID:-未知}"

    local major_version="${VERSION_ID:-0}"
    major_version="${major_version%%.*}"
    [[ "${major_version}" -ge 12 ]] || die "需要 Debian 12 或更高版本，当前为 ${VERSION_ID:-未知}"
}

install_dependencies() {
    log '安装运行依赖'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl iproute2 openssl passwd tar
}

random_hex() {
    openssl rand -hex 8
}

port_is_free() {
    local port="$1"
    ss -H -ltn | awk -v port="${port}" '$4 ~ (":" port "$") { found = 1 } END { exit found }'
}

random_port() {
    local port
    for _ in {1..50}; do
        port="$(shuf -i 20000-60000 -n 1)"
        if port_is_free "${port}"; then
            printf '%s\n' "${port}"
            return 0
        fi
    done
    die '无法找到可用的随机端口'
}

detect_arch() {
    case "$(uname -m)" in
        x86_64) printf 'amd64\n' ;;
        aarch64|arm64) printf 'arm64\n' ;;
        armv7l) printf 'armv7\n' ;;
        armv6l) printf 'armv6\n' ;;
        armv5l) printf 'armv5\n' ;;
        i386|i686) printf '386\n' ;;
        riscv64) printf 'riscv64\n' ;;
        loongarch64) printf 'loong64\n' ;;
        *) die "暂不支持的 CPU 架构：$(uname -m)" ;;
    esac
}

download_binary() {
    local arch="$1"
    local work_dir="$2"
    local release_json asset_url archive binary

    log '获取最新版本信息'
    release_json="$(curl -fsSL --retry 3 --connect-timeout 10 "${GITHUB_API}")" \
        || die '无法访问 GitHub Releases API'

    asset_url="$(printf '%s\n' "${release_json}" \
        | sed -nE 's#^[[:space:]]*"browser_download_url":[[:space:]]*"([^"]+)"[,]?$#\1#p' \
        | grep -E -m1 "/miaospeed-linux-${arch}-[0-9][^/]*\.tar\.gz$" || true)"
    [[ -n "${asset_url}" ]] || die "没有找到 ${arch} 架构的预编译文件"

    archive="${work_dir}/miaospeed.tar.gz"
    log "下载 ${asset_url}"
    curl -fL --retry 3 --connect-timeout 10 "${asset_url}" -o "${archive}" \
        || die '下载 miaospeed 失败'
    tar -tzf "${archive}" >/dev/null \
        || die '下载的文件不是有效的 tar.gz 压缩包'
    tar -xzf "${archive}" -C "${work_dir}"

    binary="$(find "${work_dir}" -maxdepth 2 -type f -name 'miaospeed*' \
        ! -name '*.tar.gz' ! -name 'LICENSE' -print -quit)"
    [[ -n "${binary}" ]] || die '压缩包中没有找到 miaospeed 可执行文件'

    install -d -m 0755 "${INSTALL_DIR}"
    install -m 0755 "${binary}" "${INSTALL_DIR}/miaospeed"
}

create_service_user() {
    if ! getent group miaospeed >/dev/null 2>&1; then
        groupadd --system miaospeed
    fi

    if ! id -u miaospeed >/dev/null 2>&1; then
        useradd --system --home-dir "${STATE_DIR}" --no-create-home \
            --gid miaospeed --shell /usr/sbin/nologin miaospeed
    fi

    install -d -o miaospeed -g miaospeed -m 0750 "${STATE_DIR}"
}

write_configuration() {
    local port="$1"
    local token="$2"
    local path="$3"

    install -d -m 0755 "${CONFIG_DIR}"
    umask 077
    cat > "${CONFIG_FILE}" <<EOF
MIAOSPEED_PORT=${port}
MIAOSPEED_TOKEN=${token}
MIAOSPEED_PATH=${path}
EOF
    chmod 0600 "${CONFIG_FILE}"
}

write_service() {
    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=MiaoSpeed backend server
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=miaospeed
Group=miaospeed
WorkingDirectory=${STATE_DIR}
EnvironmentFile=${CONFIG_FILE}
ExecStart=${INSTALL_DIR}/miaospeed server -bind 0.0.0.0:\${MIAOSPEED_PORT} -mtls -token \${MIAOSPEED_TOKEN} -path \${MIAOSPEED_PATH} -ipv6
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=${STATE_DIR}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "${SERVICE_FILE}"
}

main() {
    require_root
    check_os
    command -v systemctl >/dev/null 2>&1 || die '当前系统没有 systemctl，无法创建 systemd 服务'

    install_dependencies

    local port token path arch
    port="$(random_port)"
    token="$(random_hex)"
    path="$(random_hex)"
    arch="$(detect_arch)"
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf -- "${WORK_DIR}"' EXIT

    log "随机端口：${port}"
    log "随机 token：${token}"
    log "随机 path：${path}"

    create_service_user
    download_binary "${arch}" "${WORK_DIR}"
    write_configuration "${port}" "${token}" "${path}"
    write_service

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}"
    if systemctl is-active --quiet "${SERVICE_NAME}"; then
        systemctl restart "${SERVICE_NAME}"
    else
        systemctl start "${SERVICE_NAME}"
    fi
    if ! systemctl is-active --quiet "${SERVICE_NAME}"; then
        systemctl --no-pager --full status "${SERVICE_NAME}" || true
        die '服务启动失败，请查看 journalctl -u miaospeed'
    fi

    cat <<EOF

部署完成
端口：${port}
Token：${token}
Path：${path}

配置文件：${CONFIG_FILE}
查看状态：systemctl status ${SERVICE_NAME}
查看日志：journalctl -u ${SERVICE_NAME} -f

请在 VPS 或云平台防火墙中放行 TCP ${port} 端口。
EOF
}

main "$@"
MIAOSPEED_DEPLOY_SCRIPT
    )
}

check_debian12_support() {
    local major_version="${VER%%.*}"
    if [[ "$OS" != "debian" || ! "$major_version" =~ ^[0-9]+$ ]] || (( major_version < 12 )); then
        warn "此选项仅支持 Debian 12+"
        return 1
    fi
}

run_debian12_swap_setup() {
    check_debian12_support || return 1
    run_integrated_swap_setup
}

run_debian12_miaospeed_deploy() {
    check_debian12_support || return 1
    run_integrated_miaospeed_deploy
}

install_masscan() {
    hr
    info "正在安装 Masscan..."

    if ! command -v apt-get >/dev/null 2>&1; then
        error "此选项需要 apt-get，仅适用于 Debian/Ubuntu 系统"
        return 1
    fi

    local build_base="${TMPDIR:-/tmp}"
    if [[ ! -d "$build_base" || ! -w "$build_base" ]]; then
        build_base=/tmp
    fi
    if [[ ! -d "$build_base" || ! -w "$build_base" ]]; then
        error "找不到可写的临时目录"
        return 1
    fi

    export DEBIAN_FRONTEND=noninteractive
    if ! apt-get update || ! apt-get install -y git build-essential libpcap-dev; then
        error "Masscan 编译依赖安装失败"
        return 1
    fi

    if ! (
        set -Eeuo pipefail
        build_dir=""
        build_dir="$(mktemp -d "${build_base%/}/masscan-build.XXXXXX")"
        trap 'rm -rf -- "$build_dir"' EXIT

        info "下载 Masscan 源码并开始编译..."
        git clone --depth 1 https://github.com/robertdavidgraham/masscan.git "$build_dir/src"
        # 浅克隆没有标签，显式设置版本字符串，避免 make 调用 git describe 报无标签提示。
        make -C "$build_dir/src" -j"$(nproc)" GITVER=unknown
        install -m 0755 "$build_dir/src/bin/masscan" /usr/local/bin/masscan
    ); then
        error "Masscan 安装失败"
        return 1
    fi

    if [[ ! -x /usr/local/bin/masscan ]]; then
        error "Masscan 可执行文件安装失败"
        return 1
    fi

    # Masscan 的 --version 会在输出版本信息后返回退出码 1，这是其源码的既定行为。
    local version_output
    version_output="$(/usr/local/bin/masscan --version 2>&1 || true)"
    printf '%s\n' "$version_output"
    if [[ "$version_output" != *"Masscan version "* ]]; then
        error "Masscan 版本校验失败"
        return 1
    fi

    ok "Masscan 安装完成：/usr/local/bin/masscan"
}

install_dependency_bundle() {
    hr
    info "正在检查并安装增强依赖..."

    if ! command -v apt-get >/dev/null 2>&1; then
        error "此选项需要 apt-get，仅适用于 Debian/Ubuntu 系统"
        return 1
    fi

    local packages=(
        ca-certificates curl wget unzip sudo python3 python3-pip
        build-essential libpcap-dev screen git
        procps kmod util-linux mawk iputils-ping
        iproute2 openssl passwd tar
    )
    local filesystem_type
    filesystem_type="$(findmnt -no FSTYPE --target / 2>/dev/null || true)"
    if [[ "$filesystem_type" == "btrfs" ]]; then
        packages+=(btrfs-progs)
    fi

    export DEBIAN_FRONTEND=noninteractive
    if ! apt-get update || ! apt-get install -y --no-install-recommends "${packages[@]}"; then
        error "增强依赖安装失败"
        return 1
    fi

    ok "增强依赖已安装或已是最新版本"
}

self_update() {
    hr
    info "正在检查脚本更新..."

    if ! command -v curl >/dev/null 2>&1; then
        error "未找到 curl，无法执行自更新"
        return 1
    fi

    local update_file target current_script
    update_file="$(mktemp "${TMPDIR:-/tmp}/bbr-update.XXXXXX")" || {
        error "无法创建更新临时文件"
        return 1
    }

    if ! curl -fsSL --retry 3 --connect-timeout 10 "$SCRIPT_URL" -o "$update_file"; then
        rm -f -- "$update_file"
        error "下载最新脚本失败"
        return 1
    fi

    if ! bash -n "$update_file"; then
        rm -f -- "$update_file"
        error "下载的脚本未通过 Bash 语法检查"
        return 1
    fi

    current_script="${BASH_SOURCE[0]:-$0}"
    target="/usr/local/bin/bbr.sh"
    if [[ -f "$current_script" && -w "$current_script" ]]; then
        target="$current_script"
    fi

    if [[ -f "$target" ]] && cmp -s "$update_file" "$target"; then
        rm -f -- "$update_file"
        ok "当前已经是最新版本（${sh_ver}）"
        return 0
    fi

    if ! install -m 0755 "$update_file" "$target"; then
        rm -f -- "$update_file"
        error "无法写入更新后的脚本：$target"
        return 1
    fi
    rm -f -- "$update_file"

    ok "脚本更新完成：$target"
    if [[ "$target" != "$current_script" ]]; then
        info "当前脚本通过远程临时方式运行，后续可使用：bash $target"
    fi
}

enable_bbr_and_tcp_tune() {
    enable_bbr || return 1
    tcp_tune --yes
}

# ────────────────────────── Ubuntu/Debian 升级内核 ──────────────────────────
upgrade_kernel_debian() {
    hr
    info "为 $OS $VER 升级内核..."

    local kver major minor
    kver=$(uname -r | cut -d- -f1)
    major=$(echo "$kver" | cut -d. -f1)
    minor=$(echo "$kver" | cut -d. -f2)

    if [[ $major -gt 5 ]] || [[ $major -eq 5 && $minor -ge 4 ]]; then
        ok "当前内核 ${kver} 已满足要求，直接启用 BBR"
        enable_bbr
        return 0
    fi

    info "使用官方镜像源更新软件包列表..."

    # 恢复/使用官方源（海外 VPS 直连官方源更可靠）
    if [[ "$OS" == "ubuntu" ]]; then
        sed -i 's|https\?://mirrors\.[a-z0-9.]*\.[a-z]*/ubuntu|http://archive.ubuntu.com/ubuntu|g' /etc/apt/sources.list 2>/dev/null
    elif [[ "$OS" == "debian" ]]; then
        sed -i 's|https\?://mirrors\.[a-z0-9.]*\.[a-z]*/debian|http://deb.debian.org/debian|g' /etc/apt/sources.list 2>/dev/null
    fi

    apt-get update -qq

    local DPKG_ARCH
    DPKG_ARCH=$(dpkg --print-architecture)

    if [[ "$OS" == "ubuntu" ]]; then
        case "$VER" in
            20.*|22.*|24.*)
                info "安装 linux-generic（Ubuntu ${VER}）..."
                apt-get install -y linux-generic ;;
            18.*)
                info "安装 HWE 内核（Ubuntu 18.04）..."
                apt-get install -y --install-recommends linux-generic-hwe-18.04 ;;
            *)
                info "安装通用内核..."
                apt-get install -y --install-recommends linux-generic-hwe-16.04 2>/dev/null || \
                apt-get install -y linux-generic ;;
        esac
    elif [[ "$OS" == "debian" ]]; then
        info "安装 linux-image-${DPKG_ARCH}..."
        apt-get install -y linux-image-"$DPKG_ARCH"
    fi

    if [[ $? -eq 0 ]]; then
        echo ""
        echo -e "${GREEN}  ┌─────────────────────────────────────────────────┐${PLAIN}"
        echo -e "${GREEN}  │  ✅  内核升级完成，请重启后再启用 BBR           │${PLAIN}"
        echo -e "${GREEN}  └─────────────────────────────────────────────────┘${PLAIN}"
        echo ""
    else
        error "内核升级失败"
        return 1
    fi
}

# ────────────────────────── CentOS 升级内核 ──────────────────────────
upgrade_kernel_centos() {
    hr

    if [[ -n "$VER" && "$VER" -ge 8 ]] 2>/dev/null; then
        echo ""
        echo -e "${RED}  ┌─────────────────────────────────────────────────────┐${PLAIN}"
        echo -e "${RED}  │  ⚠  不支持 CentOS ${VER}+ 内核升级                   │${PLAIN}"
        echo -e "${RED}  │     CentOS 8+ 已停止维护，强升内核易导致系统损坏     │${PLAIN}"
        echo -e "${YELLOW}  │                                                     │${PLAIN}"
        echo -e "${YELLOW}  │  推荐迁移至：                                       │${PLAIN}"
        echo -e "${GREEN}  │    ✔  Ubuntu 20.04 / 22.04 / 24.04                │${PLAIN}"
        echo -e "${GREEN}  │    ✔  Debian 11 / 12                              │${PLAIN}"
        echo -e "${GREEN}  │    ✔  Rocky Linux 8/9 / AlmaLinux 8/9             │${PLAIN}"
        echo -e "${RED}  └─────────────────────────────────────────────────────┘${PLAIN}"
        echo ""
        read -n1 -rp "  按任意键返回..." _; return 1
    fi

    info "为 CentOS $VER 升级内核..."

    local kver major minor
    kver=$(uname -r | cut -d- -f1)
    major=$(echo "$kver" | cut -d. -f1)
    minor=$(echo "$kver" | cut -d. -f2)

    if [[ $major -gt 5 ]] || [[ $major -eq 5 && $minor -ge 4 ]]; then
        ok "内核 ${kver} 已支持 BBR，直接启用"
        enable_bbr
        return 0
    fi

    fixCentOSRepo

    if [[ "$VER" == "7" ]]; then
        grep -q "^timeout=" /etc/yum.conf || echo "timeout=60" >> /etc/yum.conf
        grep -q "^retries=" /etc/yum.conf || echo "retries=3"  >> /etc/yum.conf

        info "导入 ELRepo GPG 密钥（官方）..."
        rpm --import https://www.elrepo.org/RPM-GPG-KEY-elrepo.org 2>/dev/null

        info "安装 ELRepo 源（官方）..."
        yum install -y https://www.elrepo.org/elrepo-release-7.el7.elrepo.noarch.rpm 2>/dev/null || \
            { error "ELRepo 安装失败"; return 1; }

        yum clean all -q

        echo ""
        echo -e "${YELLOW}  ┌─────────────────────────────────────────────────┐${PLAIN}"
        echo -e "${YELLOW}  │  ℹ  正在下载内核（约 150-200MB），请耐心等待   │${PLAIN}"
        echo -e "${YELLOW}  │     如长时间无进度，可按 Ctrl+C 中断重试        │${PLAIN}"
        echo -e "${YELLOW}  └─────────────────────────────────────────────────┘${PLAIN}"
        echo ""

        local attempt=1 success=0
        while [[ $attempt -le 3 ]]; do
            info "尝试安装内核（第 ${attempt}/3 次）..."
            yum --enablerepo=elrepo-kernel install -y kernel-ml kernel-ml-devel && success=1 && break
            error "安装失败，${attempt}/3 次"; yum clean all -q; ((attempt++)); sleep 3
        done

        if [[ $success -eq 1 ]]; then
            grub2-set-default 0
            grub2-mkconfig -o /boot/grub2/grub.cfg
            echo ""
            echo -e "${GREEN}  ✅  内核升级完成，请重启后再启用 BBR${PLAIN}"
            echo ""
        else
            error "内核升级失败（3 次均未成功），请手动操作或更换系统"
            return 1
        fi
    else
        error "CentOS $VER 不支持自动升级内核"
        return 1
    fi
}

# ────────────────────────── 清理旧内核 ──────────────────────────
remove_old_kernels() {
    hr
    info "检测已安装内核..."

    if [[ "$OS" =~ centos|rhel ]]; then
        local installed_kernels kernel_count old_kernels
        installed_kernels=$(rpm -qa | grep '^kernel-[0-9]' | sort -V)
        kernel_count=$(echo "$installed_kernels" | wc -l)

        if [[ $kernel_count -gt 2 ]]; then
            echo ""
            warn "发现 ${kernel_count} 个内核，将保留最新 2 个，以下内核将被删除："
            echo "$installed_kernels" | head -n -2 | sed 's/^/    /'
            echo ""
            read -rp "  确认删除? [y/N]: " confirm_remove
            if [[ "$confirm_remove" =~ ^[Yy]$ ]]; then
                old_kernels=$(echo "$installed_kernels" | head -n -2)
                [[ -n "$old_kernels" ]] && echo "$old_kernels" | xargs yum remove -y -q
                ok "旧内核清理完成"
            else
                warn "已取消"
            fi
        else
            ok "当前内核数量 ${kernel_count} 个，无需清理"
        fi

    elif [[ "$OS" =~ debian|ubuntu ]]; then
        local current_kernel installed_kernels
        current_kernel=$(uname -r)
        installed_kernels=$(dpkg -l | grep 'linux-image-[0-9]' | awk '{print $2}')

        echo ""
        info "当前运行内核: ${BOLD}${current_kernel}${PLAIN}"
        info "已安装内核列表："
        echo "$installed_kernels" | sed 's/^/    /'
        echo ""
        read -rp "  清理非当前内核? [y/N]: " confirm_remove
        if [[ "$confirm_remove" =~ ^[Yy]$ ]]; then
            for kernel in $installed_kernels; do
                if [[ "$kernel" != *"$current_kernel"* ]]; then
                    info "移除: $kernel"
                    apt-get purge -y "$kernel" -qq 2>/dev/null
                fi
            done
            apt-get autoremove -y -qq
            ok "旧内核清理完成"
        else
            warn "已取消"
        fi
    fi
}

show_top_processes() {
    local sort_key="$1"
    local title="$2"

    printf "\n  ${BOLD}${CYAN}进程占用（%s）${PLAIN}\n" "$title"
    printf "  ${BLUE}%-8s %-10s %6s %6s %11s  %-s${PLAIN}\n" \
        "PID" "USER" "CPU%" "MEM%" "实际内存" "COMMAND"
    printf "  ${BLUE}%s${PLAIN}\n" "────────────────────────────────────────────────────────────"
    ps -eo pid=,user=,%cpu=,%mem=,rss=,comm= --sort="$sort_key" 2>/dev/null \
        | awk '
            function format_rss(kb) {
                if (kb >= 1048576) {
                    return sprintf("%.2f GB", kb / 1048576)
                }
                if (kb >= 1024) {
                    return sprintf("%.1f MB", kb / 1024)
                }
                return sprintf("%d KB", kb)
            }
            NR <= 5 {
                printf "  %-8s %-10s %6s %6s %11s  %s\n", \
                    $1, $2, $3, $4, format_rss($5), $6
            }
        '
}

# ────────────────────────── 系统状态展示 ──────────────────────────
show_status() {
    hr
    local bbr_status bbr_mod qdisc cc memory_used memory_total memory_available swap_used swap_total process_count
    check_bbr_status  && bbr_status="${GREEN}✅ 已启用${PLAIN}" || bbr_status="${RED}❌ 未启用${PLAIN}"
    if lsmod | grep -q bbr; then
        bbr_mod="${GREEN}✅ 已加载（模块）${PLAIN}"
    elif grep -q 'CONFIG_TCP_CONG_BBR=y' /boot/config-$(uname -r) 2>/dev/null \
      || zcat /proc/config.gz 2>/dev/null | grep -q 'CONFIG_TCP_CONG_BBR=y'; then
        bbr_mod="${GREEN}✅ 已内置（built-in）${PLAIN}"
    elif check_bbr_status; then
        bbr_mod="${GREEN}✅ 运行中（内置）${PLAIN}"
    else
        bbr_mod="${RED}❌ 未加载${PLAIN}"
    fi
    qdisc=$(sysctl -n net.core.default_qdisc        2>/dev/null || echo "未设置")
    cc=$(sysctl -n net.ipv4.tcp_congestion_control  2>/dev/null || echo "未设置")

    printf "  ${CYAN}%-18s${PLAIN} %s\n"    "操作系统:"   "$OS $VER"
    printf "  ${CYAN}%-18s${PLAIN} %s\n"    "系统架构:"   "$ARCH"
    printf "  ${CYAN}%-18s${PLAIN} %s\n"    "内核版本:"   "$(uname -r)"
    printf "  ${CYAN}%-18s${PLAIN}${bbr_status}\n" "BBR 状态:"
    printf "  ${CYAN}%-18s${PLAIN}${bbr_mod}\n"    "BBR 模块:"
    printf "  ${CYAN}%-18s${PLAIN} %s\n"    "队列算法:"   "$qdisc"
    printf "  ${CYAN}%-18s${PLAIN} %s\n"    "拥塞控制:"   "$cc"

    # TCP 调优状态
    if [[ -f /etc/sysctl.d/99-tcp-tune.conf ]]; then
        printf "  ${CYAN}%-18s${PLAIN} ${GREEN}✅ 已应用${PLAIN}\n" "TCP 调优:"
    else
        printf "  ${CYAN}%-18s${PLAIN} ${YELLOW}⬜ 未应用${PLAIN}\n" "TCP 调优:"
    fi

    if command -v free >/dev/null 2>&1; then
        memory_total=0
        memory_used=0
        memory_available=0
        if ! read -r memory_total memory_used memory_available < <(
            free -b | awk '/^Mem:/ { print $2, $3, $7 }'
        ); then
            memory_total=0
            memory_used=0
            memory_available=0
        fi
        swap_total=0
        swap_used=0
        if ! read -r swap_total swap_used < <(
            free -b | awk '/^Swap:/ { print $2, $3 }'
        ); then
            swap_total=0
            swap_used=0
        fi
        if [[ -n "$memory_total" && "$memory_total" -gt 0 ]]; then
            printf "  ${CYAN}%-18s${PLAIN} %s\n" "内存占用:" "$(numfmt --to=iec --suffix=B "$memory_used" 2>/dev/null || printf '%sB' "$memory_used") / $(numfmt --to=iec --suffix=B "$memory_total" 2>/dev/null || printf '%sB' "$memory_total")（可用 $(numfmt --to=iec --suffix=B "$memory_available" 2>/dev/null || printf '%sB' "$memory_available")）"
        else
            printf "  ${CYAN}%-18s${PLAIN} %s\n" "内存占用:" "无法读取"
        fi
        if [[ -n "$swap_total" && "$swap_total" -gt 0 ]]; then
            printf "  ${CYAN}%-18s${PLAIN} %s\n" "Swap 占用:" "$(numfmt --to=iec --suffix=B "$swap_used" 2>/dev/null || printf '%sB' "$swap_used") / $(numfmt --to=iec --suffix=B "$swap_total" 2>/dev/null || printf '%sB' "$swap_total")"
        else
            printf "  ${CYAN}%-18s${PLAIN} %s\n" "Swap 占用:" "未启用"
        fi
    fi

    if command -v ps >/dev/null 2>&1; then
        process_count=$(ps -e --no-headers 2>/dev/null | wc -l | tr -d ' ')
        printf "\n  ${CYAN}%-18s${PLAIN} %s\n" "进程数量:" "${process_count:-未知}"
        show_top_processes '-%cpu' 'CPU 最高'
        show_top_processes '-%mem' '内存最高'
    fi
    hr
}

# ────────────────────────── 主菜单 ──────────────────────────
show_menu() {
    clear
    show_status

    echo -e "  ${BOLD}请选择操作：${PLAIN}"
    echo ""
    echo -e "  ${GREEN}1.${PLAIN}  安装 / 启用 BBR 并 TCP 深度调优以及提高文件描述符限制  ${YELLOW}← 推荐先选此项${PLAIN}"
    echo -e "  ${GREEN}2.${PLAIN}  配置 Swap（Debian 12+）"
    echo -e "  ${GREEN}3.${PLAIN}  部署 MiaoSpeed（Debian 12+）"
    echo -e "  ${GREEN}4.${PLAIN}  安装 Masscan（Debian / Ubuntu）"
    echo -e "  ${GREEN}5.${PLAIN}  增强依赖安装（Debian / Ubuntu）"
    echo -e "  ${GREEN}7.${PLAIN}  升级内核（Ubuntu / Debian）"
    echo -e "  ${GREEN}8.${PLAIN}  升级内核（CentOS 7）"
    echo -e "  ${GREEN}9.${PLAIN}  清理旧内核                    ${YELLOW}← 释放 /boot 空间${PLAIN}"
    echo -e "  ${GREEN}10.${PLAIN} 查看当前系统状态"
    echo -e "  ${GREEN}99.${PLAIN} 自更新脚本"
    echo ""
    echo -e "  ${GREEN}0.${PLAIN}  退出"
    echo ""
    hr
    read -rp "  请输入选项 [0-5,7-10,99]: " choice
    echo ""

    case $choice in
        1)
            if check_kernel_native_bbr 2>/dev/null; then
                enable_bbr_and_tcp_tune
            else
                warn "当前内核不支持 BBR，请先选 7 或 8 升级内核"
            fi
            ;;
        2)
            run_debian12_swap_setup
            ;;
        3)
            run_debian12_miaospeed_deploy
            ;;
        4)
            install_masscan
            ;;
        5)
            install_dependency_bundle
            ;;
        7)
            if [[ "$OS" =~ debian|ubuntu ]]; then
                check_boot_space
                upgrade_kernel_debian
                read -rp "  是否现在重启? [y/N]: " reboot_now
                [[ "$reboot_now" =~ ^[Yy]$ ]] && reboot
            else
                error "此选项仅适用于 Ubuntu / Debian"
            fi
            ;;
        8)
            if [[ "$OS" =~ centos|rhel ]]; then
                check_boot_space
                upgrade_kernel_centos
                read -rp "  是否现在重启? [y/N]: " reboot_now
                [[ "$reboot_now" =~ ^[Yy]$ ]] && reboot
            else
                error "此选项仅适用于 CentOS / RHEL"
            fi
            ;;
        9)
            remove_old_kernels
            ;;
        10)
            show_status
            ;;
        99)
            self_update
            ;;
        0)
            echo -e "${GREEN}  脚本已退出。${PLAIN}"
            echo ""
            exit 0
            ;;
        *)
            error "无效选项，请输入 0-5、7-10 或 99"
            ;;
    esac

    echo ""
    read -n1 -rp "  按任意键继续..." _
    echo ""
    show_menu
}

# ════════════════════════════════════════════
#   入口：预检查 → 智能判断 → 主菜单
# ════════════════════════════════════════════
clear
echo -e "${BLUE}  ◆ 执行环境预检查...${PLAIN}"
echo ""

check_dependencies
check_network
check_virt
fixCentOSRepo

echo ""
ok "预检查完成！"
echo ""
sleep 1

show_menu
