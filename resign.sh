#!/usr/bin/env bash
#
# 客户端续签：检查 provisioning profile 的剩余寿命，快到期就重新签名 + 重装 + 拉起 App；
# 没到期但屏幕上 App 没在跑时，只重装 + 拉起，不动签名。
#
# 为什么需要它：免费开发者账号的 provisioning profile 只有 7 天寿命，过期后手机上
# 的 App 直接起不来，副屏变黑。手动做法是每周开 Xcode 按一次 ⌘R，这个脚本把它自动化。
#
# 由 launchd 任务 com.darklinden.screenstats.resign 定期调用（见 launchd/），也可以手动跑：
#
#   ./resign.sh            没到期且 App 在跑才空转；没过期但 App 没跑 → 只重装 + 拉起
#   ./resign.sh --force    无条件重新签名 + 重装（验收用）
#
# 失败重试：launchd 的定时任务固定 86400 秒（一天）一次，失败一次就要等一整天，而 profile
# 只剩几小时的时候等不起。所以任何一步失败时脚本自己重来一整轮（重新判断、重新签名、重新装），
# 默认间隔 5 分钟、最多 12 次（≈1 小时），用完了才放弃、等第二天的定时检查。
# 两个数都可用环境变量改：RESIGN_RETRY_DELAY / RESIGN_RETRY_ATTEMPTS。
#
# 账号提醒：xcodebuild 报 "No Accounts" / "No profiles for ..." 时，说明免费账号掉线了，
# 只能人工打开 Xcode › Settings › Accounts 重新登录。这时脚本会发一条 macOS 通知
# （通知中心，走 osascript，不加依赖），并在日志里写一行；一轮重试里只发一次。
# RESIGN_NOTIFY=0 可以关掉。
#
set -euo pipefail

# launchd 给的 PATH 只有 /usr/bin:/bin:/usr/sbin:/sbin，ios-deploy 在 Homebrew 下，
# 不显式加进来会找不到。
# 另外注意：本机 PATH 里的 `date` 和 `mktemp` 都被 coreutils 的 gnubin 盖成了 GNU 版，
# BSD 的 `date -j` 和 `mktemp -t PREFIX` 都不可用。所以日期运算全交给 python3，
# 临时文件一律用显式模板（`XXXXXX`），不用 `-t`。
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# pymobiledevice3 装在 Application Support 下的稳定 venv 里（由 Makefile 的 resign-deps 装）。
# 这个路径要和 Makefile 的 INSTALL_DIR 保持一致。
export PATH="$HOME/Library/Application Support/iphone-screen-stats/venv/bin:$PATH"

# 重试要靠 exec 重新拉起自己，所以先把绝对路径钉住：`bash resign.sh` 这种没有斜杠的 $0
# 在执行目录之外是找不到的。
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
cd "$(dirname "$0")"

BUNDLE_ID="com.darklinden.screenstats"
APP_ID="LBSBA5HK8X.$BUNDLE_ID"
DEVICE_UDID="${IOS_DEVICE_UDID:-e7fba5418946ae08f8e9978c9b1fe446dea67faf}"
APP="build/ios/Build/Products/Debug-iphoneos/ScreenStats.app"
PROFILE_DIR="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"

# 剩余寿命低于这个天数就重新签。默认 3 天——比 7 天留出余量，万一某次没成
# （手机没插、Mac 睡着、keychain 锁着），后面每天还有机会补。
THRESHOLD_DAYS="${RESIGN_THRESHOLD_DAYS:-3}"

# 安装重试：ios-deploy 偶发 0xe8000084 / UNKN（构建刚结束时的设备枚举竞态，2026-11-16 实测
# 同一命令重试即成功）。给它几次机会，别让一次瞬时故障判死整轮续签。
INSTALL_ATTEMPTS="${RESIGN_INSTALL_ATTEMPTS:-3}"
INSTALL_RETRY_DELAY="${RESIGN_INSTALL_RETRY_DELAY:-5}"
# 环境变量写错（空/非数字/0）时退回默认值，否则 while 条件与 sleep 会把脚本弄挂。
case "$INSTALL_ATTEMPTS" in ''|*[!0-9]*) INSTALL_ATTEMPTS=3 ;; esac
case "$INSTALL_RETRY_DELAY" in ''|*[!0-9]*) INSTALL_RETRY_DELAY=5 ;; esac
[ "$INSTALL_ATTEMPTS" -ge 1 ] || INSTALL_ATTEMPTS=3

# 整轮失败后的重试（见文件头的说明）。RESIGN_RETRY_LEFT / RESIGN_ATTEMPT 是跨 exec 传的
# 计数器，由上一轮写进环境变量，别指望 shell 变量能活到下一轮。
RETRY_DELAY="${RESIGN_RETRY_DELAY:-300}"
RETRY_ATTEMPTS="${RESIGN_RETRY_ATTEMPTS:-12}"
RETRY_LEFT="${RESIGN_RETRY_LEFT:-$RETRY_ATTEMPTS}"
ATTEMPT="${RESIGN_ATTEMPT:-1}"
case "$RETRY_DELAY" in ''|*[!0-9]*) RETRY_DELAY=300 ;; esac
case "$RETRY_ATTEMPTS" in ''|*[!0-9]*) RETRY_ATTEMPTS=12 ;; esac
case "$RETRY_LEFT" in ''|*[!0-9]*) RETRY_LEFT=$RETRY_ATTEMPTS ;; esac
case "$ATTEMPT" in ''|*[!0-9]*) ATTEMPT=1 ;; esac

# 账号掉线时发一条 macOS 通知（通知中心），提示人工去 Xcode 重新登录。
# 用 osascript 而不是 terminal-notifier：不引入新依赖。RESIGN_NOTIFY=0 可整体关掉。
# RESIGN_NOTIFIED 跟着重试一起传下去，免得重试 12 轮就弹 12 条。
RESIGN_NOTIFY="${RESIGN_NOTIFY:-1}"
NOTIFIED="${RESIGN_NOTIFIED:-0}"

# exec 重拉自己时要原样带上的参数（目前只有 --force）。空数组在 bash 3.2 + set -u 下
# 直接展开会报 unbound variable，所以展开处一律带上 `+` 保护。
ORIG_ARGS=("$@")

FORCE="${1:-}"
[ "$FORCE" = "--force" ] || FORCE=""

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# xcodebuild 的失败输出里有没有「账号/签名资格掉了」这类只能人工处理的痕迹。
# 目前的证据（2026-11-29）：`error: No Accounts: Add a new account in Accounts settings.`
# 和 `No profiles for 'com.darklinden.screenstats' were found`。设备没插、构建脚本写错
# 之类不进这个判断，那些不需要人登录。
needs_relogin() {
    grep -qE 'No Accounts|No profiles for|Unable to authenticate' "$1"
}

# 提示人工重登。osascript 失败（没有通知权限等）不让整轮挂掉——日志里照样有记录。
notify_relogin() {
    [ "$NOTIFIED" = 1 ] && return 0
    NOTIFIED=1
    log "看起来要重新登录 Xcode 账号（Settings › Accounts），发通知"
    [ "$RESIGN_NOTIFY" = 1 ] || { log "  RESIGN_NOTIFY=0，不发通知"; return 0; }
    osascript -e 'display notification "免费账号的签名掉了，iPhone 副屏随时会黑。打开 Xcode › Settings › Accounts 重新登录一次就好。" with title "ScreenStats 续签需要你登录一次" sound name "Basso"' \
        >/dev/null 2>&1 || log "  通知没发出去（osascript 被拦），只能靠日志"
}

# 任何一步失败都走这里：还有重试机会就睡一会儿、重新跑完一整轮；没机会了才放弃。
# 用 exec 而不是循环，是因为每一轮都必须从「判断要不要动手」重新开始，不能带着半截状态
# （比如上一轮已经把旧 profile 挪走了、但构建失败了）。
retry_or_exit() {
    if [ "$RETRY_LEFT" -gt 0 ]; then
        log "第 ${ATTEMPT} 轮失败，${RETRY_DELAY} 秒后重来（第 $((ATTEMPT + 1)) 轮，还剩 $((RETRY_LEFT - 1)) 次重试）"
        sleep "$RETRY_DELAY"
        exec env RESIGN_RETRY_LEFT=$((RETRY_LEFT - 1)) RESIGN_ATTEMPT=$((ATTEMPT + 1)) \
            RESIGN_NOTIFIED=$NOTIFIED "$SELF" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
    fi
    log "第 ${ATTEMPT} 轮失败且重试用完，放弃，等下一次定时检查"
    exit 1
}

# 列出本地所有属于本 App ID 的 profile，每行「路径<TAB>到期时间戳」。
# 用 python 而不是 plutil：`security cms -D` 的输出是多行 plist，
# 走管道喂给 plutil 不如直接在 python 里解。
matching_profiles() {
    python3 - "$PROFILE_DIR" "$APP_ID" <<'PY'
import glob, os, plistlib, subprocess, sys

profile_dir, app_id = sys.argv[1], sys.argv[2]
for path in sorted(glob.glob(os.path.join(profile_dir, "*.mobileprovision"))):
    try:
        raw = subprocess.run(["security", "cms", "-D", "-i", path],
                             capture_output=True, check=True).stdout
        pl = plistlib.loads(raw)
    except Exception:
        continue
    if (pl.get("Entitlements") or {}).get("application-identifier") != app_id:
        continue
    exp = pl.get("ExpirationDate")
    print("%s\t%d" % (path, int(exp.timestamp()) if exp else -1))
PY
}

# 单个 profile 还剩几天（<0 表示已过期或读不出来）。$1 = profile 路径。
profile_left_days() {
    python3 - "$1" <<'PY'
import plistlib, subprocess, sys, time
raw = subprocess.run(["security", "cms", "-D", "-i", sys.argv[1]],
                     capture_output=True, check=True).stdout
exp = plistlib.loads(raw).get("ExpirationDate")
print((int(exp.timestamp()) - int(time.time())) // 86400 if exp else -1)
PY
}

# 设备上 App 的 pid。拿不到（手机没插、ios-deploy 瞬时 UNKN）就返回空串，调用方按「没在跑」处理。
running_pid() {
    # `|| true`：pipefail 下 ios-deploy 查不到设备会返回非零，别让它在 set -e 里把整轮脚本带走。
    ios-deploy --id "$DEVICE_UDID" --bundle_id "$BUNDLE_ID" --get_pid 2>/dev/null \
        | tr -d '\n' | sed 's/.*pid: *//' || true
}

# --- 1. 判断要不要动手 -------------------------------------------------------

NEED_RESIGN=0

if [ -n "$FORCE" ]; then
    log "收到 --force，无条件重新签名"
    NEED_RESIGN=1
else
    first_line="$(matching_profiles | head -1)"
    if [ -z "$first_line" ]; then
        log "本地没有 $APP_ID 的 profile，按已过期处理"
        left_days=-1
    else
        exp_epoch="${first_line##*	}"
        left_days=$(( (exp_epoch - $(date +%s)) / 86400 ))
    fi
    log "profile 剩余寿命 ${left_days} 天（阈值 ${THRESHOLD_DAYS} 天）"
    if [ "$left_days" -gt "$THRESHOLD_DAYS" ]; then
        # profile 还新，不代表屏幕上还有东西：装失败/被系统回收后，光靠「天数够」会一直跳过。
        pid="$(running_pid)"
        case "$pid" in
            ''|'-1'|*[!0-9]*)
                log "还没到期，但 App 没在跑（pid='$pid'）——只重装 + 拉起，不重签"
                NEED_RESIGN=0
                ;;
            *)
                log "还没到期，App 已在跑（pid=${pid}），跳过"
                exit 0
                ;;
        esac
    else
        log "接近或已经到期，开始续签"
        NEED_RESIGN=1
    fi
fi

# 只重装的分支要求：产物存在，且产物里内嵌的 profile 还有效。否则装上去就是过期签名，
# 拉起必失败；而「天数够」又会让后续每天重复装同一份过期产物，屏幕黑到 profile 剩 3 天。
if [ "$NEED_RESIGN" -eq 0 ]; then
    if [ ! -d "$APP" ]; then
        log "本地没有已构建的 App（${APP}），退回完整续签"
        NEED_RESIGN=1
    else
        app_days="$(profile_left_days "$APP/embedded.mobileprovision" 2>/dev/null || echo -1)"
        # 只接受「可选负号 + 数字」；其它一律当作读不出来（-1），避免 [ ... ] 比较报错后 fail-open。
        if [[ ! "$app_days" =~ ^-?[0-9]+$ ]]; then app_days=-1; fi
        if [ "$app_days" -lt 0 ]; then
            log "构建产物内嵌的 profile 读不出来，退回完整续签"
            NEED_RESIGN=1
        elif [ "$app_days" -eq 0 ]; then
            log "构建产物内嵌的 profile 不足 1 天就过期，退回完整续签"
            NEED_RESIGN=1
        fi
    fi
fi

# 只重装的分支跳过 2、3 两步：不碰 profile、不重编，直接装上次构建好的 App。
if [ "$NEED_RESIGN" -eq 1 ]; then

# --- 2. 逼 Xcode 发一张新 profile --------------------------------------------

# 本地 profile 还有效时，`xcodebuild -allowProvisioningUpdates` 会直接复用它、
# 不会主动续期（2026-11-03 实测）。把旧的移走，Xcode 才会去要新的——
# 同一次实验里新 profile 确实被建出来了（UUID 与创建时间都变了）。
old_profiles="$(matching_profiles | cut -f1)"
if [ -n "$old_profiles" ]; then
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if ! trash "$p"; then
            log "失败：移不走旧 profile ${p}（后面可能拿到同一张，续签就不算真的完成）"
            retry_or_exit
        fi
        log "旧 profile 已移入废纸篓：$(basename "$p")"
    done <<< "$old_profiles"
fi

# --- 3. 重新签名（会自动向 Apple 要新 profile）--------------------------------

# xcodebuild 的输出有几百行，全灌进 launchd 日志就没法看了。成功时只留一行，
# 失败时把末尾 25 行吐出来——足够定位。
log "重新构建并签名"
build_log="$(mktemp "${TMPDIR:-/tmp}/screenstats-resign-build.XXXXXX")"
if ! make ios-device-build > "$build_log" 2>&1; then
    log "失败：重新签名没成功，输出末尾 25 行："
    tail -n 25 "$build_log" | while IFS= read -r line; do log "  $line"; done
    if needs_relogin "$build_log"; then notify_relogin; fi
    trash "$build_log" 2>/dev/null || true
    retry_or_exit
fi
trash "$build_log" 2>/dev/null || true
log "重新构建并签名：成功"

fi  # NEED_RESIGN：只重装时 2、3 步都跳过

# --- 4. 装到真机并拉起 -------------------------------------------------------

# 装用 ios-deploy。它的退出码不可信（装成功时 --justlaunch 返回 1），判据看输出里的
# `[100%] Installed package <路径>`。顺带一提，它这一下也会把 DeveloperDiskImage 挂上，
# 下面 DVT 启动正需要那个。
installed=0
attempt=1
tried=0
while [ "$attempt" -le "$INSTALL_ATTEMPTS" ]; do
    tried=$((tried + 1))
    log "装到真机 ${DEVICE_UDID}（第 ${attempt}/${INSTALL_ATTEMPTS} 次）"
    deploy_log="$(mktemp "${TMPDIR:-/tmp}/screenstats-resign-deploy.XXXXXX")"
    ios-deploy --id "$DEVICE_UDID" --bundle "$APP" --no-wifi --justlaunch > "$deploy_log" 2>&1 || true

    if grep -q "Installed package" "$deploy_log"; then
        installed=1
        grep -E "Installed package" "$deploy_log" | while IFS= read -r line; do log "  $line"; done
        trash "$deploy_log" 2>/dev/null || true
        break
    fi

    # 失败时只留末尾 8 行：完整输出几百行，灌进 launchd 日志会淹掉上下文。
    log "  第 ${attempt} 次没装上，输出末尾 8 行："
    tail -n 8 "$deploy_log" | while IFS= read -r line; do log "  $line"; done
    trash "$deploy_log" 2>/dev/null || true
    if [ "$attempt" -lt "$INSTALL_ATTEMPTS" ]; then
        log "  ${INSTALL_RETRY_DELAY} 秒后重试"
        sleep "$INSTALL_RETRY_DELAY"
    fi
    attempt=$((attempt + 1))
done

if [ "$installed" -ne 1 ]; then
    log "失败：装了 ${tried} 次都没成功"
    retry_or_exit
fi

# 拉起**不能**用 ios-deploy：它是拿调试器启动 App 的，命令一退 App 就被系统回收
# （--justlaunch / -I / -N 三种模式都实测过，全部死在 detach 那一刻）。
# 改用 DVT——也就是 Xcode / Instruments 那条启动线，不挂调试器，命令退出后 App 照常跑
# （实测 pid 稳定存活 30 秒以上）。
log "用 DVT 拉起 App"
if ! pymobiledevice3 developer dvt launch "$BUNDLE_ID" > /dev/null 2>&1; then
    log "失败：DVT 拉起没成功（DeveloperDiskImage 挂上了吗？试试 pymobiledevice3 mounter auto-mount）"
    retry_or_exit
fi

# 成功判据看 pid，不看任何命令的退出码。
sleep 3
pid="$(ios-deploy --id "$DEVICE_UDID" --bundle_id "$BUNDLE_ID" --get_pid 2>/dev/null | tr -d '\n' | sed 's/.*pid: *//' || true)"
case "$pid" in
    ''|'-1'|*[!0-9]*)
        log "失败：拉起后 App 不在跑（pid='$pid'）"
        retry_or_exit
        ;;
esac
log "  已在跑，pid=$pid"

if [ "$NEED_RESIGN" -eq 1 ]; then
    log "完成：已重新签名、重装并拉起 App"
else
    log "完成：profile 仍有效，已重装并拉起 App"
fi
