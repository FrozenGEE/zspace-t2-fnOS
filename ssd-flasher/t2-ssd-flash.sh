#!/bin/sh
# =============================================================================
# 极空间 ZSpace T2 (RK3568) 无 SD 卡 / M.2 SSD + 原厂 SSH 免拆机刷入飞牛 fnOS
# 版本: fnOS 1.2.1011 (Kernel 6.18.18.c1202-trim, 首次开机自动扩满全盘 eMMC)
#
# 原理与防砖设计:
#   1. 刷前检查: 校验架构、禁止从 eMMC 运行、校验载荷 SHA256 与 zstd 完整性。
#   2. 原厂备份: 自动将原机 eMMC 前 16 MiB (GPT+SPL+U-Boot) 与 p7 oem (MAC/密钥)
#                备份到本刷机包所在的 M.2 SSD 目录。
#   3. 纯内存脱离运行: 将自带的纯静态 busybox + zstd 拷贝到内存 tmpfs，停掉极空间服务、
#                卸载/只读化 eMMC 分区后，用 setsid 脱离 SSH 在纯内存中执行刷写。
#   4. 防半砖写入顺序: 先将前 12 MiB (GPT+SPL+U-Boot) 暂存内存，流式写完后 6548 MiB
#                全部系统分区并校验精确写入 1637 块 (4MiB)，确认无误后再用 <0.5 秒
#                写入前 12 MiB 引导头，并回读比对 SHA256 逐字节一致后重启。
#
# 用法:
#   sudo sh t2-ssd-flash.sh              # 正式刷写 (需手动输入 YES 确认)
#   sudo sh t2-ssd-flash.sh --dry-run    # 安全演练 (仅做校验与备份，不写 eMMC)
#   sudo sh t2-ssd-flash.sh --no-backup  # 跳过原厂 oem 备份
# =============================================================================

set -eu

PAYLOAD_NAME="fnos-t2-emmc.img.zst"
PAYLOAD_SHA256="d85d517be6da6ca380c024a86e705cc56b544a2665e10bae8e01bb05fa192d50"
EXPECT_RAW_BYTES=6878658560
EXPECT_HEAD_BYTES=12582912
EXPECT_TAIL_BLOCKS=1637
TARGET_DEV="/dev/mmcblk0"
RAM_DIR="/tmp/t2ram"

DRY_RUN=0
DO_BACKUP=1
AUTO_YES=0
FORCE_BOARD=0

for arg in "$@"; do
    case "$arg" in
        --dry-run)     DRY_RUN=1 ;;
        --no-backup)   DO_BACKUP=0 ;;
        --yes)         AUTO_YES=1 ;;
        --force-board) FORCE_BOARD=1 ;;
        -h|--help)
            sed -n '2,25p' "$0"
            exit 0
            ;;
        *)
            echo "未知参数: $arg (可用 --dry-run / --no-backup / --yes / --force-board)" >&2
            exit 2
            ;;
    esac
done

say() { printf '[T2-SSD-FLASH] %s\n' "$*"; }
die() { printf '[T2-SSD-FLASH] 错误: %s\n' "$*" >&2; exit 1; }

# 1. 基础环境检查
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限运行 (例如: sudo sh $0)"
ARCH="$(uname -m)"
[ "$ARCH" = "aarch64" ] || die "仅支持 aarch64 架构，当前为: $ARCH"

if [ "$FORCE_BOARD" -eq 0 ]; then
    BOARD_INFO="$(tr '\0' ' ' < /proc/device-tree/compatible 2>/dev/null || true) $(tr '\0' ' ' < /proc/device-tree/model 2>/dev/null || true)"
    case "$BOARD_INFO" in
        *rk3568*|*RK3568*|*zspace*|*ZSpace*|*T2*) ;;
        *) die "未检测到 RK3568 / ZSpace T2 主板 ($BOARD_INFO)；如确认无误可加 --force-board" ;;
    esac
fi

[ -b "$TARGET_DEV" ] || die "未找到目标 eMMC 设备 $TARGET_DEV"

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

# 若用户从极空间 FUSE 合并池 (/tmp/zfsv3/...) 运行，停服务后 FUSE 会断开，自动切换到原生 NVMe 挂载点 (/data_n*)
case "$SCRIPT_DIR" in
    /tmp/zfsv3/*)
        REAL_SH="$(find /data_n* -maxdepth 6 -name t2-ssd-flash.sh 2>/dev/null | head -n 1 || true)"
        if [ -n "$REAL_SH" ] && [ -f "$REAL_SH" ]; then
            SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$REAL_SH")" && pwd)"
            say "检测到 FUSE 虚拟路径，已自动切换至底层 NVMe 路径: $SCRIPT_DIR"
        else
            die "当前位于 FUSE 路径 ($SCRIPT_DIR)，请改用原生路径 (如 /data_n001/...) 运行！"
        fi
        ;;
esac

PAYLOAD="$SCRIPT_DIR/$PAYLOAD_NAME"
SRC_BB="$SCRIPT_DIR/bin/busybox"
SRC_ZSTD="$SCRIPT_DIR/bin/zstd"

[ -f "$PAYLOAD" ]  || die "缺少镜像载荷: $PAYLOAD"
[ -f "$SRC_BB" ]   || die "缺少静态工具: $SRC_BB"
[ -f "$SRC_ZSTD" ] || die "缺少静态工具: $SRC_ZSTD"

# 2. 禁止将刷机包放在 eMMC (/dev/mmcblk0) 上运行！
SRC_DEV="$(df -P "$SCRIPT_DIR" 2>/dev/null | awk 'NR==2{print $1}')"
SRC_REAL="$(readlink -f "$SRC_DEV" 2>/dev/null || echo "$SRC_DEV")"
case "$SRC_DEV:$SRC_REAL" in
    */mmcblk0*)
        die "刷机包当前位于 eMMC ($SRC_DEV) 上！严禁从被覆写的磁盘本身运行，请把整个文件夹拷到 M.2 SSD (如 /data_n001 或 /vol1) 或外接 U 盘后再执行！"
        ;;
esac
say "刷机包目录: $SCRIPT_DIR (所在设备: $SRC_DEV)"

# 3. 挂载独立内存 tmpfs 并装载静态 busybox / zstd
mkdir -p "$RAM_DIR"
if ! mountpoint -q "$RAM_DIR" 2>/dev/null; then
    mount -t tmpfs -o size=64M,mode=0755 tmpfs "$RAM_DIR"
fi
cp -f "$SRC_BB" "$RAM_DIR/busybox"
cp -f "$SRC_ZSTD" "$RAM_DIR/zstd"
chmod 0755 "$RAM_DIR/busybox" "$RAM_DIR/zstd"

"$RAM_DIR/busybox" --help >/dev/null 2>&1 || die "静态 busybox 无法在当前系统运行"
"$RAM_DIR/zstd" --version >/dev/null 2>&1 || die "静态 zstd 无法在当前系统运行"

EMMC_BYTES="$("$RAM_DIR/busybox" blockdev --getsize64 "$TARGET_DEV" 2>/dev/null || echo 0)"
[ "$EMMC_BYTES" -ge "$EXPECT_RAW_BYTES" ] || die "$TARGET_DEV 容量不足 ($EMMC_BYTES < $EXPECT_RAW_BYTES)"
say "目标设备: $TARGET_DEV (容量 $((EMMC_BYTES / 1024 / 1024)) MiB)"

# 4. 刷前双重完整性校验 (SHA256 + zstd -t)
say "正在校验 $PAYLOAD_NAME 的 SHA256 (约需 15~30 秒)..."
GOT_SHA="$("$RAM_DIR/busybox" sha256sum "$PAYLOAD" | "$RAM_DIR/busybox" awk '{print $1}')"
if [ "$GOT_SHA" != "$PAYLOAD_SHA256" ]; then
    die "SHA256 校验失败！期望=$PAYLOAD_SHA256 实际=$GOT_SHA (文件可能传输损坏，已中止，未写入任何数据)"
fi
say "SHA256 校验通过: $GOT_SHA"

say "正在校验 zstd 压缩流完整性..."
"$RAM_DIR/zstd" -t "$PAYLOAD" || die "zstd 完整性校验失败，已中止，未写入任何数据"
say "zstd 压缩流校验通过！"

# 5. 自动备份原厂引导与 OEM (MAC/SN/密钥) 到 M.2 SSD
if [ "$DO_BACKUP" -eq 1 ]; then
    BAK_DIR="$SCRIPT_DIR/backup-emmc-factory-$(date +%Y%m%d-%H%M%S)"
    if mkdir -p "$BAK_DIR" 2>/dev/null; then
        say "正在备份原机 eMMC 引导区与出厂分区信息到: $BAK_DIR"
        "$RAM_DIR/busybox" dd if="$TARGET_DEV" of="$BAK_DIR/emmc-first-16M.bin" bs=4M count=4 2>/dev/null || true
        cat /proc/partitions > "$BAK_DIR/partitions.txt" 2>/dev/null || true
        if [ -b /dev/mmcblk0p7 ]; then
            P7_BYTES="$("$RAM_DIR/busybox" blockdev --getsize64 /dev/mmcblk0p7 2>/dev/null || echo 0)"
            if [ "$P7_BYTES" -gt 0 ] && [ "$P7_BYTES" -le 268435456 ]; then
                say "检测到原厂 p7 oem 分区 ($((P7_BYTES / 1024 / 1024)) MiB)，一并备份..."
                "$RAM_DIR/busybox" dd if=/dev/mmcblk0p7 of="$BAK_DIR/p7-oem.img" bs=4M 2>/dev/null || true
            fi
        fi
        sync
        say "原厂备份完成！(保存在你的 SSD 里，建议妥善留存)"
    else
        say "提示: 无法在 $SCRIPT_DIR 创建备份目录 (可能为只读文件系统)，跳过备份"
    fi
fi

# 6. 交互确认
printf '\n================================================================\n'
printf '  即将将飞牛 fnOS 1.2.1011 刷入极空间 T2 的 eMMC (%s)\n' "$TARGET_DEV"
printf '  - 目标 eMMC 原有系统将被【完整覆写】\n'
printf '  - 你的 M.2 SSD 数据【不会被清空】\n'
printf '  - 刷写期间红绿灯交替闪烁 + 心电图心跳声，【严禁断电】！\n'
printf '  - 刷写完成后绿灯常亮 + “叮咚”两遍并自动重启\n'
if [ "$DRY_RUN" -eq 1 ]; then
    printf '  [当前为 --dry-run 演练模式，不会向 eMMC 写入任何字节]\n'
fi
printf '================================================================\n'

if [ "$DRY_RUN" -eq 1 ]; then
    say "--dry-run 演练全部通过！硬件、载荷校验、静态工具和备份均正常，未写入 eMMC。"
    umount "$RAM_DIR" 2>/dev/null || true
    exit 0
fi

if [ "$AUTO_YES" -eq 0 ]; then
    printf '确认开始刷写 eMMC，请输入大写 YES 后回车: '
    read -r ANS
    [ "$ANS" = "YES" ] || die "已取消刷写，未修改任何数据。"
fi

# 7. 在内存 tmpfs 中生成脱离运行的纯静态刷写脚本
cat > "$RAM_DIR/do_flash.sh" <<DOEOF
#!/tmp/t2ram/busybox sh
BB=/tmp/t2ram/busybox
ZSTD=/tmp/t2ram/zstd
PAYLOAD="$PAYLOAD"
TARGET="$TARGET_DEV"
LOG=/tmp/t2ram/flash.log

log() {
    \$BB printf '[%s] %s\n' "\$(\$BB date +%H:%M:%S)" "\$*"
}

# --- LED & 蜂鸣器自动探测 (兼容 ZOS 5.10 / fnOS 6.18 / Mainline 7.3) ---
LED_RED=""
LED_GREEN=""
for d in /sys/class/leds/*; do
    [ -d "\$d" ] || continue
    bn="\${d##*/}"
    case "\$bn" in
        *power*red*|*red*power*|red:power) LED_RED="\$d" ;;
        *power*green*|*green*power*|green:power) LED_GREEN="\$d" ;;
    esac
done

led_set() {
    [ -n "\$1" ] && [ -d "\$1" ] || return 0
    echo none > "\$1/trigger" 2>/dev/null || true
    echo "\$2" > "\$1/brightness" 2>/dev/null || true
}

BEEPER_PWM=""
beep_init() {
    [ -n "\$BEEPER_PWM" ] && [ -d "\$BEEPER_PWM" ] && return 0
    if [ -w /sys/class/gpio/export ] && [ ! -d /sys/class/gpio/gpio104 ]; then
        echo 104 > /sys/class/gpio/export 2>/dev/null || true
        \$BB usleep 100000 2>/dev/null || \$BB sleep 1
    fi
    if [ -d /sys/class/gpio/gpio104 ]; then
        echo out > /sys/class/gpio/gpio104/direction 2>/dev/null || true
        echo 1 > /sys/class/gpio/gpio104/value 2>/dev/null || true
    fi
    _chip=""
    for _c in /sys/class/pwm/pwmchip*; do
        [ -d "\$_c" ] || continue
        case "\$(\$BB readlink -f "\$_c/device/of_node" 2>/dev/null || true)" in
            *fe6e0020*) _chip="\$_c"; break ;;
        esac
    done
    [ -n "\$_chip" ] || return 0
    BEEPER_PWM="\$_chip/pwm0"
    if [ ! -d "\$BEEPER_PWM" ]; then
        echo 0 > "\$_chip/export" 2>/dev/null || true
        \$BB usleep 100000 2>/dev/null || \$BB sleep 1
    fi
    [ -d "\$BEEPER_PWM" ] || { BEEPER_PWM=""; return 0; }
    echo 0 > "\$BEEPER_PWM/enable" 2>/dev/null || true
}

beep_off() {
    [ -n "\$BEEPER_PWM" ] && [ -d "\$BEEPER_PWM" ] && echo 0 > "\$BEEPER_PWM/enable" 2>/dev/null || true
}

beep_tone() { # \$1 = period_ns, \$2 = duration_us
    beep_init
    [ -n "\$BEEPER_PWM" ] && [ -d "\$BEEPER_PWM" ] || return 0
    _per=\$1
    _us=\$2
    _half=\$(( _per / 2 ))
    echo 0 > "\$BEEPER_PWM/enable" 2>/dev/null || true
    echo 0 > "\$BEEPER_PWM/duty_cycle" 2>/dev/null || true
    echo "\$_per" > "\$BEEPER_PWM/period" 2>/dev/null || true
    echo "\$_half" > "\$BEEPER_PWM/duty_cycle" 2>/dev/null || true
    echo normal > "\$BEEPER_PWM/polarity" 2>/dev/null || true
    echo 1 > "\$BEEPER_PWM/enable" 2>/dev/null || true
    \$BB usleep "\$_us" 2>/dev/null || \$BB sleep 1
    echo 0 > "\$BEEPER_PWM/enable" 2>/dev/null || true
}

beep_dingdong() {
    beep_tone 337838 220000; \$BB usleep 40000; beep_tone 425713 450000
    \$BB usleep 250000
    beep_tone 337838 220000; \$BB usleep 40000; beep_tone 425713 450000
    beep_off
}

beep_fail() {
    beep_off
    beep_tone 555555 200000; \$BB usleep 120000; beep_tone 555555 200000
    beep_off
}

BLINK_PID=""
start_heartbeat() {
    (
        _t=0
        while :; do
            led_set "\$LED_RED" 1
            led_set "\$LED_GREEN" 0
            if [ "\$_t" -eq 0 ]; then
                beep_tone 350000 60000
                \$BB usleep 190000
                _t=1
            else
                \$BB usleep 250000
                _t=0
            fi
            led_set "\$LED_RED" 0
            led_set "\$LED_GREEN" 1
            \$BB usleep 250000
        done
    ) &
    BLINK_PID=\$!
}

stop_heartbeat() {
    [ -n "\$BLINK_PID" ] && \$BB kill "\$BLINK_PID" 2>/dev/null || true
    [ -n "\$BLINK_PID" ] && wait "\$BLINK_PID" 2>/dev/null || true
    BLINK_PID=""
    beep_off
}

fail_abort() {
    stop_heartbeat
    led_set "\$LED_GREEN" 0
    led_set "\$LED_RED" 1
    beep_fail
    log "刷写中止: \$*"
    exit 1
}

log "=== 阶段 1/4: 停止占用 eMMC 的系统服务并卸载辅助分区 ==="
led_set "\$LED_GREEN" 0
led_set "\$LED_RED" 1
beep_tone 350000 500000

# 停止极空间 ZOS / 飞牛 / 常见数据库与日志服务 (保留 sshd 与当前内存脚本)
[ -x /zspace/shell/stop.sh ] && /zspace/shell/stop.sh >/dev/null 2>&1 || true
for svc in docker containerd mysql mariadb postgresql nginx openresty smbd nmbd cron rsyslog syslog-ng systemd-journald accountsrv filestor_service mediasrv; do
    systemctl stop "\$svc" >/dev/null 2>&1 || true
done
\$BB swapoff -a 2>/dev/null || true
\$BB sync

# 卸载所有非根的 mmcblk0 分区 (如 /zspace, /zspace/applications/logs, /boot, /oem)
for mp in \$(\$BB awk '\$1 ~ /^\/dev\/mmcblk0p/ && \$2 != "/" {print \$2}' /proc/mounts | \$BB sort -r); do
    log "卸载 eMMC 分区: \$mp"
    \$BB umount "\$mp" 2>/dev/null || \$BB umount -l "\$mp" 2>/dev/null || true
done
\$BB sync
# 尝试将根分区转为只读，最大程度避免写回冲突
\$BB mount -o remount,ro / 2>/dev/null || true
\$BB sync

log "=== 阶段 2/4: 开始防半砖写入 (先写后 6548 MiB 分区，暂不覆盖前 12 MiB 引导) ==="
log "红绿灯交替闪烁 + 心电图心跳声期间，严禁断电！"
start_heartbeat

\$BB rm -f /tmp/t2ram/head_12m.bin /tmp/t2ram/dd_tail.err
if ! "\$ZSTD" -dc "\$PAYLOAD" | (
    "\$BB" dd of=/tmp/t2ram/head_12m.bin bs=4M count=3 iflag=fullblock 2>/dev/null || exit 11
    "\$BB" dd of="\$TARGET" bs=4M seek=3 iflag=fullblock conv=fsync 2>/tmp/t2ram/dd_tail.err || exit 12
); then
    fail_abort "解压或写入尾部系统分区失败 (原机前 12 MiB 引导未被覆盖！)"
fi

# 严格校验暂存引导头与尾部写入块数
HEAD_SZ="\$(\$BB stat -c %s /tmp/t2ram/head_12m.bin 2>/dev/null || echo 0)"
[ "\$HEAD_SZ" -eq $EXPECT_HEAD_BYTES ] || fail_abort "引导头大小异常 (\$HEAD_SZ != $EXPECT_HEAD_BYTES)，原机引导未改动！"
\$BB grep -q "^${EXPECT_TAIL_BLOCKS}+0 records out" /tmp/t2ram/dd_tail.err || fail_abort "尾部写入块数不匹配 (\$(\$BB cat /tmp/t2ram/dd_tail.err))，原机引导未改动！"

# 校验引导头魔数 (GPT 'EFI PART' @ 512 + SPL 'RKNS' @ 32768)
GPT_SIG="\$(\$BB dd if=/tmp/t2ram/head_12m.bin bs=1 skip=512 count=8 2>/dev/null)"
SPL_SIG="\$(\$BB dd if=/tmp/t2ram/head_12m.bin bs=1 skip=32768 count=4 2>/dev/null)"
[ "\$GPT_SIG" = "EFI PART" ] || fail_abort "引导头 GPT 签名异常"
[ "\$SPL_SIG" = "RKNS" ]     || fail_abort "引导头 SPL 签名异常"
log "后 6548 MiB 系统分区写入完毕 (精确 1637 块)，引导头校验通过！"

log "=== 阶段 3/4: 写入前 12 MiB 引导头 (GPT + SPL + U-Boot) 并回读校验 ==="
HEAD_SHA="\$(\$BB sha256sum /tmp/t2ram/head_12m.bin | \$BB awk '{print \$1}')"
"\$BB" dd if=/tmp/t2ram/head_12m.bin of="\$TARGET" bs=4M count=3 conv=fsync,notrunc 2>/dev/null || fail_abort "写入前 12 MiB 引导头失败"
\$BB sync
\$BB blockdev --flushbufs "\$TARGET" 2>/dev/null || true

READBACK_SHA="\$("\$BB" dd if="\$TARGET" bs=4M count=3 2>/dev/null | "\$BB" sha256sum | "\$BB" awk '{print \$1}')"
if [ "\$READBACK_SHA" != "\$HEAD_SHA" ]; then
    fail_abort "引导头回读校验不一致！期望=\$HEAD_SHA 实际=\$READBACK_SHA"
fi
log "引导头回读 SHA256 逐字节一致: \$READBACK_SHA"
\$BB sync

log "=== 阶段 4/4: 刷写全部完成！播放提示音并重启进入飞牛 fnOS ==="
stop_heartbeat
led_set "\$LED_RED" 0
led_set "\$LED_GREEN" 1
beep_dingdong
\$BB sync
\$BB sleep 2

log "正在触发系统重启 (若 10 秒内未自动重启，短按一次电源键开机即可)..."
echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
echo b > /proc/sysrq-trigger 2>/dev/null || true
\$BB sleep 2
\$BB reboot -f 2>/dev/null || true
DOEOF

chmod 0755 "$RAM_DIR/do_flash.sh"
: > "$RAM_DIR/flash.log"

say "正在内存中启动独立刷写进程 (即使 SSH 断开也会在后台自动完成并重启)..."
"$RAM_DIR/busybox" setsid "$RAM_DIR/busybox" sh "$RAM_DIR/do_flash.sh" </dev/null >"$RAM_DIR/flash.log" 2>&1 &
FLASH_PID=$!

# 实时输出进度日志，直到完成/重启
"$RAM_DIR/busybox" tail -f "$RAM_DIR/flash.log" 2>/dev/null &
TAIL_PID=$!
wait "$FLASH_PID" 2>/dev/null || true
sleep 1
kill "$TAIL_PID" 2>/dev/null || true
