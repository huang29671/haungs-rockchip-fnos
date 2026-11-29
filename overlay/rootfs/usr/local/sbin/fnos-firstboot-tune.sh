#!/bin/bash
# fnos-lite 首次启动调优（systemd oneshot，只跑一次）
# 只做运行时可安全切换的项；失败一律不阻塞开机
set -u

MARK_DIR="/var/lib/fnos-lite"
MARK="$MARK_DIR/firstboot-done"
[[ -f "$MARK" ]] && exit 0
mkdir -p "$MARK_DIR"

log() { echo "[fnos-lite] $*"; }

# 1) BBR（内核模块存在才启用）
if modprobe tcp_bbr 2>/dev/null && [[ -d /sys/module/tcp_bbr ]]; then
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-fnos-lite-bbr.conf
  sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
  sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true
  log "BBR 已启用"
else
  log "内核无 tcp_bbr，跳过拥塞控制优化"
fi

# 2) WiFi 省电关闭（笔记本式省电会导致 NAS 断流与延迟抖动）
for i in $(ls /sys/class/net 2>/dev/null | grep -E '^wl'); do
  iw dev "$i" set power_save off >/dev/null 2>&1 && log "$i power_save=off" || log "$i 关闭省电失败（忽略）"
done

# 3) 记录一次启动基线，便于后续对比
{
  echo "firstboot_at=$(date -Is)"
  echo "kernel=$(uname -r)"
  echo "mem=$(free -m | awk '/Mem:/{print $2}')MB"
} > "$MARK_DIR/firstboot-baseline.txt"

date -Is > "$MARK"
log "首次启动调优完成"
exit 0
