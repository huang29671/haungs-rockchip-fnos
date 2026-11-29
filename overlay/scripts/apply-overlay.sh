#!/bin/bash
# ============================================================
# fnos Lite 定制层注入脚本（在 buildfnos.sh 挂载 root 分区后执行）
# 用法: apply-overlay.sh <ROOT_MOUNT> <DEVICE>
# 设计原则：
#   1) 只动 rootfs 内的固件与配置文件，不碰 boot/内核/分区表
#   2) 每个被覆盖的文件先备份到 /root/<BACKUP_DIR_NAME>-<日期>/
#   3) 任一步失败不中断整包构建（记录 WARN，继续出包）
# ============================================================
set -uo pipefail

ROOT_MOUNT="${1:?need root mount}"
DEVICE_LC=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OVERLAY_SRC="$HERE/rootfs"

# 读取构建开关
CONF="$(dirname "$HERE")/build.conf"
[[ -f "$CONF" ]] && source "$CONF"
WIFI_FIX="${WIFI_FIX:-1}"
SYS_TUNE="${SYS_TUNE:-1}"
WIFI_FW_REPO="${WIFI_FW_REPO:-armbian/firmware}"
WIFI_FW_BRANCH="${WIFI_FW_BRANCH:-master}"
WIFI_FW_BIN="${WIFI_FW_BIN:-brcmfmac43430b0-sdio.bin}"
WIFI_FW_TXT="${WIFI_FW_TXT:-brcmfmac43430b0-sdio.txt}"
BACKUP_DIR_NAME="${BACKUP_DIR_NAME:-fnos-lite-backup}"

STAMP=$(date +%Y%m%d-%H%M)
BACKUP_DIR="$ROOT_MOUNT/root/${BACKUP_DIR_NAME}-${STAMP}"
LOG="$ROOT_MOUNT/root/${BACKUP_DIR_NAME}-${STAMP}.log"
mkdir -p "$BACKUP_DIR"

say() { echo "$*" | tee -a "$LOG"; }
warn() { echo "⚠️  $*" | tee -a "$LOG"; }

[[ -d "$ROOT_MOUNT/etc" ]] || { echo "❌ rootfs 结构异常: $ROOT_MOUNT"; exit 1; }

backup_if_exists() {
  local target="$1"
  [[ -e "$target" ]] || return 0
  local rel="${target#$ROOT_MOUNT/}"
  local dst="$BACKUP_DIR/$rel"
  mkdir -p "$(dirname "$dst")"
  cp -a "$target" "$dst" 2>/dev/null && say "  备份 $rel"
}

# ------------------------------------------------------------
# 1. WiFi 修复：AP6236(BCM43430b0) 固件 + NVram + 板卡专用名
# ------------------------------------------------------------
wifi_fix() {
  if [[ "$DEVICE_LC" != "rockpi-4b" ]]; then
    say "ℹ️ 非 rockpi-4b 设备，跳过 WiFi 修复"
    return 0
  fi

  say "📶 WiFi 修复开始（AP6236 / BCM43430b0）"

  local fw_dirs=()
  [[ -d "$ROOT_MOUNT/usr/lib/firmware/brcm" ]] && fw_dirs+=("$ROOT_MOUNT/usr/lib/firmware/brcm")
  if [[ -d "$ROOT_MOUNT/lib/firmware/brcm" && ! -L "$ROOT_MOUNT/lib/firmware" ]]; then
    fw_dirs+=("$ROOT_MOUNT/lib/firmware/brcm")
  fi
  if [[ ${#fw_dirs[@]} -eq 0 ]]; then
    mkdir -p "$ROOT_MOUNT/usr/lib/firmware/brcm"
    fw_dirs+=("$ROOT_MOUNT/usr/lib/firmware/brcm")
    say "  镜像无 brcm 固件目录，已创建"
  fi

  local work
  work=$(mktemp -d)
  local bin_urls=(
    "https://cdn.jsdelivr.net/gh/${WIFI_FW_REPO}@${WIFI_FW_BRANCH}/brcm/${WIFI_FW_BIN}"
    "https://raw.githubusercontent.com/${WIFI_FW_REPO}/${WIFI_FW_BRANCH}/brcm/${WIFI_FW_BIN}"
  )
  local txt_urls=(
    "https://cdn.jsdelivr.net/gh/${WIFI_FW_REPO}@${WIFI_FW_BRANCH}/brcm/${WIFI_FW_TXT}"
    "https://raw.githubusercontent.com/${WIFI_FW_REPO}/${WIFI_FW_BRANCH}/brcm/${WIFI_FW_TXT}"
  )

  fetch() {
    local out="$1"; shift
    local u
    for u in "$@"; do
      if curl -fsSL --retry 3 --connect-timeout 20 -o "$out" "$u"; then
        [[ -s "$out" ]] && { say "  下载成功 $(basename "$out") <- $u"; return 0; }
      fi
    done
    warn "下载失败: $(basename "$out")"
    return 1
  }

  local got_bin=0 got_txt=0
  fetch "$work/$WIFI_FW_BIN" "${bin_urls[@]}" && got_bin=1
  fetch "$work/$WIFI_FW_TXT" "${txt_urls[@]}" && got_txt=1

  if [[ $got_bin -eq 1 ]]; then
    local fwver
    fwver=$(strings "$work/$WIFI_FW_BIN" 2>/dev/null | grep -m1 'Version: 9' || true)
    say "  固件内部版本: ${fwver:-未知}"
  fi

  # 板卡专用文件名：驱动按 /proc/device-tree/compatible 依次尝试
  local compat_names=("radxa,rockpi4b" "rockchip,rk3399-rock-pi-4b" "radxa,rock-pi-4b")
  local dir name
  for dir in "${fw_dirs[@]}"; do
    if [[ $got_bin -eq 1 ]]; then
      for name in "${compat_names[@]}"; do
        local tgt="$dir/brcmfmac43430b0-sdio.${name}.bin"
        backup_if_exists "$tgt"
        cp -f "$work/$WIFI_FW_BIN" "$tgt" && say "  写入 $(basename "$tgt")"
      done
      # 通用名兜底（芯片 ID 未带 b0 后缀时驱动会回落到这里）
      for name in "brcmfmac43430b0-sdio.bin" "brcmfmac43430-sdio.bin"; do
        local tgt="$dir/$name"
        if [[ ! -f "$tgt" ]]; then
          cp -f "$work/$WIFI_FW_BIN" "$tgt" && say "  补齐兜底 $(name)"
        else
          say "  已存在，保留原文件 $(name)"
        fi
      done
    fi
    if [[ $got_txt -eq 1 ]]; then
      for name in "${compat_names[@]}"; do
        local tgt="$dir/brcmfmac43430b0-sdio.${name}.txt"
        backup_if_exists "$tgt"
        cp -f "$work/$WIFI_FW_TXT" "$tgt" && say "  写入 $(basename "$tgt")"
      done
      local tgt="$dir/brcmfmac43430b0-sdio.txt"
      if [[ ! -f "$tgt" ]]; then
        cp -f "$work/$WIFI_FW_TXT" "$tgt" && say "  补齐兜底 brcmfmac43430b0-sdio.txt"
      fi
    fi
  done

  # 记录：把本次注入的固件清单固化进 rootfs，便于刷机后核对
  {
    echo "# fnos-lite wifi injection ${STAMP}"
    echo "device=${DEVICE_LC}"
    echo "firmware=${WIFI_FW_BIN}"
    echo "nvram=${WIFI_FW_TXT}"
    echo "dirs=${fw_dirs[*]}"
  } > "$ROOT_MOUNT/etc/fnos-lite-wifi.txt"

  rm -rf "$work"
  say "📶 WiFi 修复写入完成"
}

# ------------------------------------------------------------
# 2. 系统优化：把 overlay/rootfs 覆盖进镜像 + 启用首启单元
# ------------------------------------------------------------
system_tune() {
  say "🛠 系统优化层写入"
  if [[ ! -d "$OVERLAY_SRC" ]]; then
    warn "overlay/rootfs 不存在，跳过"
    return 0
  fi
  local f rel
  while IFS= read -r f; do
    rel="${f#$OVERLAY_SRC/}"
    backup_if_exists "$ROOT_MOUNT/$rel"
    mkdir -p "$ROOT_MOUNT/$(dirname "$rel")"
    cp -a "$f" "$ROOT_MOUNT/$rel" && say "  写入 /$rel"
  done < <(find "$OVERLAY_SRC" -type f)

  # 用符号链接 enable 单元，无需 chroot
  local wants="$ROOT_MOUNT/etc/systemd/system/multi-user.target.wants"
  mkdir -p "$wants"
  local unit link
  for unit in fnos-firstboot-tune.service wifi-powersave-off.service; do
    if [[ -f "$ROOT_MOUNT/etc/systemd/system/$unit" ]]; then
      link="$wants/$unit"
      [[ -e "$link" ]] || ln -s "/etc/systemd/system/$unit" "$link"
      say "  已 enable $unit"
    fi
  done

  chmod +x "$ROOT_MOUNT/usr/local/sbin/fnos-firstboot-tune.sh" 2>/dev/null || true
}

# ------------------------------------------------------------
# 3. 镜像标识（刷机后可一眼确认这是 Lite 包）
# ------------------------------------------------------------
stamp_image() {
  {
    echo "FnOS Lite Image (rockchip-fnos fork build)"
    echo "build_time=${STAMP}"
    echo "device=${DEVICE_LC}"
    echo "wifi_fix=${WIFI_FIX}"
    echo "sys_tune=${SYS_TUNE}"
    echo "commit=${GITHUB_SHA:-local}"
    echo "run=${GITHUB_RUN_NUMBER:-local}"
  } > "$ROOT_MOUNT/etc/fnos-lite-release"
  say "🏷 已写入 /etc/fnos-lite-release"
}

[[ "$WIFI_FIX" == "1" ]] && wifi_fix
[[ "$SYS_TUNE" == "1" ]] && system_tune
stamp_image

say "✅ 定制层注入完成（备份目录: /root/${BACKUP_DIR_NAME}-${STAMP}）"
exit 0
