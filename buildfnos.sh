#!/bin/bash
# FNNAS 镜像自动修改与打包脚本（CI / GitHub Actions 专用）
# [Lite v0.1 改造] 新增 rootfs 定制层：WiFi(AP6236) 修复 + 系统优化
# 定制开关集中在仓库根 build.conf，无需改 workflow

set -euo pipefail

echo "========================================"
echo "FNNAS 镜像自动修改与打包脚本 (CI版 / Lite v0.1)"
echo "========================================"
echo

: "${DEVICE:?❌ 请指定 DEVICE，例如：DEVICE=Orangepi-r1plus-lts}"

IMG_DIR="fnnas-arm64"
OUT_DIR="$(pwd)/out"
UBOOT_BASE="uboot"
UBOOT_PATH=""

ROOT_SIZE="${ROOT_SIZE:-6}"   # GiB（默认 6）

ROOT_MOUNT="/mnt/fnnas_root"
BOOT_MOUNT="/mnt/fnnas_boot"

# ==================== Lite 定制开关 ====================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "$SCRIPT_DIR/build.conf" ]]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/build.conf"
  echo "✅ 已加载 build.conf"
fi
WIFI_FIX="${WIFI_FIX:-1}"
SYS_TUNE="${SYS_TUNE:-1}"
IMAGE_SUFFIX="${IMAGE_SUFFIX:-lite}"
echo "   开关: WIFI_FIX=$WIFI_FIX SYS_TUNE=$SYS_TUNE 后缀=$IMAGE_SUFFIX"
echo

mkdir -p "$OUT_DIR" || { echo "❌ 创建输出目录失败"; exit 1; }

SOC_MATCHES=()
DEVICE_LC=$(printf '%s' "$DEVICE" | tr '[:upper:]' '[:lower:]')
for soc_dir in "$UBOOT_BASE"/*; do
  [[ -d "$soc_dir" ]] || continue
  shopt -s nullglob
  for dev_dir in "$soc_dir"/*; do
    [[ -d "$dev_dir" ]] || continue
    dev_base=$(basename "$dev_dir")
    dev_lc=$(printf '%s' "$dev_base" | tr '[:upper:]' '[:lower:]')
    [[ "$dev_lc" == "$DEVICE_LC" ]] && SOC_MATCHES+=("$dev_dir")
  done
done

if [[ ${#SOC_MATCHES[@]} -eq 0 ]]; then
  echo "❌ 未在 $UBOOT_BASE/*/<device> 找到设备目录 (不区分大小写): $DEVICE"; exit 1
elif [[ ${#SOC_MATCHES[@]} -gt 1 ]]; then
  echo "❌ 找到多个匹配目录，无法确定:";
  printf ' - %s\n' "${SOC_MATCHES[@]}"
  exit 1
else
  UBOOT_PATH="${SOC_MATCHES[0]}"
  echo "✅ 使用设备目录: $UBOOT_PATH"

  # ==================== 核心修复：启动格式判定逻辑 ====================
  # Rock Pi 4B 强制锁定 Group B，完全无视外部传入的 BOOT_GROUP 参数
  # 原因：已清理 Group A 冗余文件，Group A 启动会导致 PMIC 初始化错误、WiFi 供电失效
  DEVICE_LC=$(printf '%s' "$DEVICE" | tr '[:upper:]' '[:lower:]')
  if [[ "$DEVICE_LC" == "rockpi-4b" ]]; then
    echo "ℹ️ Rock Pi 4B 强制锁定 BOOT_GROUP=B（已移除 Group A 冗余文件，防止启动故障）"
    BOOT_GROUP_RAW="B"
  else
    # 非 Rock Pi 4B 设备，支持传入 BOOT_GROUP 参数或自动检测
    BOOT_GROUP_RAW="${BOOT_GROUP:-auto}"
  fi
  # 统一转为大写，后续逻辑仅使用 BOOT_GROUP_UPPER
  BOOT_GROUP_UPPER=$(printf '%s' "$BOOT_GROUP_RAW" | tr '[:lower:]' '[:upper:]')
  # ================================================================
fi

ORIGINAL_IMG=$(find "$IMG_DIR" -maxdepth 1 -name "*.img" | head -n 1)
[[ -n "$ORIGINAL_IMG" ]] || { echo "❌ 未找到原始 .img 镜像"; exit 1; }
echo "✅ 找到原始镜像: $ORIGINAL_IMG"

TIMESTAMP=$(date +%Y%m%d)
SUFFIX_PART=""
[[ -n "$IMAGE_SUFFIX" ]] && SUFFIX_PART="_${IMAGE_SUFFIX}"
MODIFIED_IMG="$OUT_DIR/${DEVICE}_${TIMESTAMP}${SUFFIX_PART}.img"

echo "📋 创建镜像副本:"
echo "   $MODIFIED_IMG"
cp "$ORIGINAL_IMG" "$MODIFIED_IMG" || { echo "❌ 复制镜像失败"; exit 1; }

echo
echo "1️⃣ 校验设备目录: $DEVICE"
shopt -s nullglob
[[ -f "$UBOOT_PATH/fnEnv.txt" ]] || { echo "❌ 缺少 $UBOOT_PATH/fnEnv.txt"; exit 1; }

has_group_a=0
has_group_b=0

[[ -f "$UBOOT_PATH/idbloader.img" && -f "$UBOOT_PATH/u-boot.itb" ]] && has_group_a=1
[[ -f "$UBOOT_PATH/idbloader.bin" && -f "$UBOOT_PATH/uboot.img" && -f "$UBOOT_PATH/trust.bin" ]] && has_group_b=1

if [[ "$BOOT_GROUP_UPPER" == "AUTO" ]]; then
  if [[ $has_group_a -eq 1 && $has_group_b -eq 1 ]]; then
    echo "❌ 同时存在两种启动格式，请通过 BOOT_GROUP=A 或 BOOT_GROUP=B 指定"; exit 1
  elif [[ $has_group_a -eq 1 ]]; then
    BOOT_GROUP_UPPER="A"
  elif [[ $has_group_b -eq 1 ]]; then
    BOOT_GROUP_UPPER="B"
  else
    echo "❌ 未找到可用的启动文件组 (A 或 B)"; exit 1
  fi
elif [[ "$BOOT_GROUP_UPPER" == "A" ]]; then
  [[ $has_group_a -eq 1 ]] || { echo "❌ 已指定 BOOT_GROUP=A 但缺少 idbloader.img/u-boot.itb"; exit 1; }
elif [[ "$BOOT_GROUP_UPPER" == "B" ]]; then
  [[ $has_group_b -eq 1 ]] || { echo "❌ 已指定 BOOT_GROUP=B 但缺少 idbloader.bin/uboot.img/trust.bin"; exit 1; }
else
  echo "❌ BOOT_GROUP 仅支持 A/B/auto"; exit 1
fi

echo "✅ 设备文件齐全 (使用启动格式: $BOOT_GROUP_UPPER)"

echo
echo "2️⃣ 注入 Rockchip Bootloader ($BOOT_GROUP_UPPER)"

if [[ "$BOOT_GROUP_UPPER" == "A" ]]; then
  sudo dd if="$UBOOT_PATH/idbloader.img" of="$MODIFIED_IMG" bs=512 seek=64 conv=notrunc,fsync status=none || { echo "❌ 写入 idbloader.img 失败"; exit 1; }
  sudo dd if="$UBOOT_PATH/u-boot.itb"    of="$MODIFIED_IMG" bs=512 seek=16384 conv=notrunc,fsync status=none || { echo "❌ 写入 u-boot.itb 失败"; exit 1; }
else
  sudo dd if="$UBOOT_PATH/idbloader.bin" of="$MODIFIED_IMG" bs=512 seek=64 conv=notrunc,fsync status=none || { echo "❌ 写入 idbloader.bin 失败"; exit 1; }
  sudo dd if="$UBOOT_PATH/uboot.img"    of="$MODIFIED_IMG" bs=512 seek=16384 conv=notrunc,fsync status=none || { echo "❌ 写入 uboot.img 失败"; exit 1; }
  sudo dd if="$UBOOT_PATH/trust.bin"     of="$MODIFIED_IMG" bs=512 seek=24576 conv=notrunc,fsync status=none || { echo "❌ 写入 trust.bin 失败"; exit 1; }
fi
sync
echo "✅ Bootloader 注入完成"

echo
echo "3️⃣ 挂载镜像并修改配置"

sudo mkdir -p "$BOOT_MOUNT" "$ROOT_MOUNT" || { echo "❌ 创建挂载目录失败"; exit 1; }

cleanup() {
  sudo umount "$BOOT_MOUNT" 2>/dev/null || true
  sudo umount "$ROOT_MOUNT" 2>/dev/null || true
  [[ -n "${LOOP_DEVICE:-}" ]] && sudo losetup -d "$LOOP_DEVICE" 2>/dev/null || true
}
trap cleanup EXIT

LOOP_DEVICE=$(sudo losetup -fP --show "$MODIFIED_IMG") || { echo "❌ losetup 失败"; exit 1; }
echo "🔗 Loop 设备: $LOOP_DEVICE"

sleep 2

BOOT_PART="${LOOP_DEVICE}p1"
[[ -e "$BOOT_PART" ]] || BOOT_PART="${LOOP_DEVICE}1"
[[ -e "$BOOT_PART" ]] || { echo "❌ boot 分区不存在"; exit 1; }

sudo mount "$BOOT_PART" "$BOOT_MOUNT" || { echo "❌ 挂载 boot 分区失败"; exit 1; }
echo "✏️ 替换 boot 分区 fnEnv.txt"
sudo cp "$UBOOT_PATH/fnEnv.txt" "$BOOT_MOUNT/fnEnv.txt" || { echo "❌ 写入 fnEnv.txt 失败"; exit 1; }

# 检查并处理 extlinux.conf
EXTLINUX_CONF_PATH="$BOOT_MOUNT/extlinux/extlinux.conf"
UBOOT_EXTLINUX_PATH="$UBOOT_PATH/extlinux.conf"

if [[ -f "$EXTLINUX_CONF_PATH" ]]; then
  if [[ -f "$UBOOT_EXTLINUX_PATH" ]]; then
    echo "✏️ 替换 extlinux/extlinux.conf"
    sudo cp "$UBOOT_EXTLINUX_PATH" "$EXTLINUX_CONF_PATH" || { echo "❌ 写入 extlinux.conf 失败"; exit 1; }
  else
    echo "⚠️ 找到 $EXTLINUX_CONF_PATH 但 $UBOOT_EXTLINUX_PATH 不存在"
  fi
else
  echo "ℹ️ 未找到 $EXTLINUX_CONF_PATH，跳过处理"
fi

# Rock Pi 4B: 强制覆盖 DTB，避免飞牛原版错误 DTB 导致 WiFi 挂掉
shopt -s nullglob
DTB_FILES=("$UBOOT_PATH"/*.dtb)
if [[ ${#DTB_FILES[@]} -eq 0 ]]; then
  echo "❌ 未在 $UBOOT_PATH 中找到 DTB 文件"
  exit 1
fi
DTB_TARGET_DIR="$BOOT_MOUNT/dtb/rockchip"
sudo mkdir -p "$DTB_TARGET_DIR"
for dtb_file in "${DTB_FILES[@]}"; do
  dtb_filename=$(basename "$dtb_file")
  dest="$DTB_TARGET_DIR/$dtb_filename"
  echo "✏️ 强制覆盖 DTB 文件: $dtb_filename"
  sudo cp "$dtb_file" "$dest" || { echo "❌ 复制 $dtb_filename 失败"; exit 1; }
done

sudo umount "$BOOT_MOUNT" || { echo "❌ 卸载 boot 分区失败"; exit 1; }

ROOT_PART="${LOOP_DEVICE}p2"
[[ -e "$ROOT_PART" ]] || ROOT_PART="${LOOP_DEVICE}2"
[[ -e "$ROOT_PART" ]] || { echo "❌ root 分区不存在"; exit 1; }

sudo mount "$ROOT_PART" "$ROOT_MOUNT" || { echo "❌ 挂载 root 分区失败"; exit 1; }

# 处理 resize-rootfs.sh
RESIZE_ROOTFS_PATH="$ROOT_MOUNT/usr/trim/bin/resize-rootfs.sh"
if [[ -f "$RESIZE_ROOTFS_PATH" ]]; then
  echo "✏️ 修改 resize-rootfs.sh (目标大小: ${ROOT_SIZE}GiB)"
  sudo sed -i "s/64/$ROOT_SIZE/g" "$RESIZE_ROOTFS_PATH" || { echo "❌ 修改 resize-rootfs.sh 失败"; exit 1; }
else
  echo "⚠️ 未找到 resize-rootfs.sh"
fi

echo
echo "4️⃣ Lite 定制层注入（WiFi + 系统优化）"
if [[ -x "$SCRIPT_DIR/overlay/scripts/apply-overlay.sh" || -f "$SCRIPT_DIR/overlay/scripts/apply-overlay.sh" ]]; then
  if sudo -E bash "$SCRIPT_DIR/overlay/scripts/apply-overlay.sh" "$ROOT_MOUNT" "$DEVICE"; then
    echo "✅ 定制层注入成功"
  else
    # 初级包策略：定制层失败不阻断出包，但日志里必须可见
    echo "⚠️ 定制层注入失败，继续生成基础包（请查看上面日志）"
  fi
else
  echo "⚠️ 未找到 overlay/scripts/apply-overlay.sh，跳过定制层"
fi

sudo umount "$ROOT_MOUNT" || { echo "❌ 卸载 root 分区失败"; exit 1; }

cleanup
echo "✅ 分区处理完成"

echo
echo "========================================"
echo "🎉 处理完成"
echo "📦 设备: $DEVICE"
echo "📁 输出目录: $OUT_DIR"
echo "📦 镜像文件: $(basename "$MODIFIED_IMG")"
echo "🧩 定制: WiFi=$WIFI_FIX 优化=$SYS_TUNE"
echo "========================================"
exit 0
