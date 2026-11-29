# rockchip-fnos Lite v0.1 改造说明

> 基线：`mingxiaoyu/rockchip-fnos`（fork → `huang29671/haungs-rockchip-fnos`，分支 `main`）
> 目标：不动 workflow，只靠仓库根 `build.conf` 生效，Action 一键出「WiFi 可用 + 已优化」的初级包。

## 一、改了哪些文件

| 文件 | 类型 | 说明 |
|---|---|---|
| `buildfnos.sh` | 修改 | 新增「4️⃣ Lite 定制层注入」段落；镜像名追加后缀；末尾打印定制开关 |
| `build.conf` | 新增 | 构建开关（WIFI_FIX / SYS_TUNE / 固件源 / 镜像后缀），**不需要动 workflow** |
| `overlay/scripts/apply-overlay.sh` | 新增 | 真正往 rootfs 里写固件与配置的脚本，带备份与失败降级 |
| `overlay/rootfs/etc/sysctl.d/99-fnos-lite.conf` | 新增 | 内存/文件句柄/网络并发/panic 自恢复调优 |
| `overlay/rootfs/etc/modprobe.d/fnos-lite-brcmfmac.conf` | 新增 | brcmfmac 参数（roamoff=1、feature_disable=0x82000） |
| `overlay/rootfs/etc/docker/daemon.json` | 新增 | Docker 日志轮转（10m×3）+ live-restore，防日志撑爆盘 |
| `overlay/rootfs/usr/local/sbin/fnos-firstboot-tune.sh` | 新增 | 首次启动一次性调优（BBR、关 WiFi 省电、记录基线） |
| `overlay/rootfs/etc/systemd/system/fnos-firstboot-tune.service` | 新增 | 首启单元（挂载时用 wants 符号链接 enable，无需 chroot） |
| `overlay/rootfs/etc/systemd/system/wifi-powersave-off.service` | 新增 | 每次开机把无线省电关掉，防断流 |

## 二、WiFi 修复原理（AP6236 / BCM43430b0）

1. 板载 WiFi 是 **SDIO 接口 AP6236 = BCM43430b0**，但 DTB 报的是 `radxa,rockpi4b`（Rock Pi 4B 原配是 AP6256/BCM43455）。
2. `brcmfmac` 驱动按 `<芯片ID>-sdio.<compatible>.bin` 找板卡专用固件 → 镜像里只有 43455 系列，**43430b0 板卡专用文件缺失**，于是驱动加载失败、`wlan0` 不出现。
3. 本包在构建期从 `armbian/firmware` 拉取 `brcmfmac43430b0-sdio.bin/.txt`，并派生三套 compatible 别名写进 rootfs：
   - `brcmfmac43430b0-sdio.radxa,rockpi4b.bin/.txt`
   - `brcmfmac43430b0-sdio.rockchip,rk3399-rock-pi-4b.bin/.txt`
   - `brcmfmac43430b0-sdio.radxa,rock-pi-4b.bin/.txt`
   另补 `brcmfmac43430b0-sdio.bin` / `brcmfmac43430-sdio.bin` 作通用兜底。
4. 全程 **不碰内核、不碰 boot 分区、不编译模块**（驱动本身 mainline in-tree）。

## 三、刷机后验证清单（按顺序执行）

```bash
# 0) 确认是 Lite 包
cat /etc/fnos-lite-release
cat /etc/fnos-lite-wifi.txt

# 1) 固件是否就位
ls -l /usr/lib/firmware/brcm/brcmfmac43430b0*
md5sum /usr/lib/firmware/brcm/brcmfmac43430b0-sdio.radxa,rockpi4b.bin

# 2) 驱动加载与芯片识别
dmesg | grep -i -E 'brcmfmac|bcrmf' | tail -40

# 3) 网卡出现
ip link show | grep -E '^[0-9]+: wl'

# 4) 系统优化是否生效
sysctl vm.swappiness net.core.somaxconn fs.inotify.max_user_watches
sysctl net.ipv4.tcp_congestion_control
cat /etc/docker/daemon.json && systemctl show docker -p LogDriver
systemctl status fnos-firstboot-tune.service wifi-powersave-off.service --no-pager
```

判据：`dmesg` 出现 `brcmfmac: ... firmware: ...brcmfmac43430b0-sdio.radxa,rockpi4b.bin` 且 `wlan0` 存在 = WiFi 修复成功。

## 四、回滚

所有被覆盖文件在刷机后都能在 `/root/fnos-lite-backup-<时间戳>/` 找到原文件，同目录有 `.log` 记录本次注入动作：
- 只想撤 WiFi：`cp -a /root/fnos-lite-backup-*/usr/lib/firmware/brcm/. /usr/lib/firmware/brcm/`
- 只想撤优化：删掉 `/etc/sysctl.d/99-fnos-lite.conf`、`/etc/docker/daemon.json`、两个 systemd 单元后 `systemctl daemon-reload`
- 彻底回退：重刷不带 Lite 的原包（`WIFI_FIX=0` + `SYS_TUNE=0` 重建一次即可得到纯净包）

## 五、已知边界（v0.1 不做的事）

- 不替换内核、不编译第三方模块（`brcmfmac` 走内核 in-tree）
- 不改分区表、不动 `idbloader/uboot/trust`（沿用上游逻辑，Group B）
- 不做 chroot 内 apt 操作（x86 runner 无法执行 arm64 二进制）
- 43436 版固件（9.88.4.77）暂不引入：`armbian/firmware` 只有 `43436s`，与实测用的 `43436` 不完全同名；待实机确认后再作为可选源加入 v0.2

---

## 六、v0.1.1 修订（2026-11-29，CI 首包实测后）

### 6.1 修掉的脚本缺陷

`overlay/scripts/apply-overlay.sh` 通用名兜底分支把变量误写成命令替换 `$(name)`，导致日志出现
`line 116: name: command not found` / `line 118: name: command not found`。
文件本身照样写入（`cp` 在 `say` 之前已执行），只是日志少打印文件名。已改为 `$name`。
首包 `rockpi-4b_20261129_lite.img` 功能完整、可直接刷；本修订只为让日志干净。

### 6.2 固件版本实测更正（重要）

CI 首包实际下载并写入的 `brcmfmac43430b0-sdio.bin`，`strings` 读出的内部标识为：

```
43436b0-roml/sdio-g-pool-p2p-pno-pktfilter-keepalive-aoe-mchan-proptxstatus-ampduhostreorder-lpc-wl11u-rcc-fmc-wepso-ccx-okc-anqpo-srmem-srfast-11nprop-hs20sta-ak-bcm_ftrs-neeze-akiss-ndoe-rssiindur
Version: 9.88.4.16 (d853e07@shgit)  (r)
CRC: f2be5651  Date: Fri 2018-07-20 13:31:37 CST
Ucode Ver: 1043.20741  FWID: 01-f5575e5
```

结论更正：**`armbian/firmware` 里名为 `brcmfmac43430b0-sdio.bin` 的文件，内部就是 43436 系（`43436b0-roml`）固件**，
与第 69 行"43436 暂不引入"的旧判断不符。因此 v0.1 引入的固件实质上已经是 43436 内核，
无需再找 `43436s` 变体；`9.88.4.16` 即本包实测版本，刷机后核对 dmesg 应见 `43436b0-roml` 与 `9.88.4.16`。

### 6.3 CI 首包验证结果

- run：https://github.com/huang29671/haungs-rockchip-fnos/actions/runs/46228265883（completed / success）
- 资产：`rockpi-4b_20261129_lite.img.xz`（1753.1 MB）
- 日志逐项确认：Bootloader(B) 注入、boot 分区 `fnEnv.txt`/`extlinux.conf` 替换、DTB 强制覆盖、`resize-rootfs.sh` 改 48GiB、
  固件 bin/txt 共 8 个板卡文件名写入 + 3 个通用名兜底、系统优化 6 个文件写入、两个 systemd 单元已 enable、`/etc/fnos-lite-release` 已写
- 备份目录：`/root/fnos-lite-backup-20261129-0516`