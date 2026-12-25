#!/bin/bash
# ============================================================
# macOS 智能视频压缩服务 V2.1
#
# 核心功能：
# 1. 扫描监控目录中的视频
# 2. 任何时长都按体积上限判断：每小时 300MiB 是最大值
# 3. 体积已经不超过这个上限的，不入队，也不压缩
# 4. 体积超过这个上限的才压缩；压完仍超过上限就继续加档
# 5. 加档从该路径已完成的下一档继续，最多 P5
# 6. 超过上限的视频，预估收益偏低也继续入队
# 7. 预估节省按超出每小时 300MiB 上限的体积计算，并从大到小排序
# 8. 实际收益不足时不替换原文件
# 9. 历史数据库记录路径、指纹和压缩级别
# 10. 文件大小和修改时间没变时，复用已有指纹和探测记录
# 11. 重扫不另写扫描日志
# 12. 临时文件放在原文件同目录，安全替换
# 13. 替换失败或中途退出时，删掉新建文件，保留原文件
# 14. HDR 视频保护
# 15. FFmpeg 失败时保留原始文件
# 16. 状态目录和数据库在每次访问前检查、自动恢复
# 17. 队列文件创建失败时明确报错，不伪装成无任务
# 18. 防止同一用户重复启动多个压缩服务实例
# 19. 按设定间隔重新扫描
#
# 启动：
# caffeinate -d -i -m -s bash ~/Documents/compress_videos.sh
#
# ============================================================

set -o pipefail

# ============================================================
# 一、基础配置
# ============================================================

# 扫描目录
DOWNLOADS_DIR=("$HOME/Downloads" "$HOME/Movies")

# 最小视频文件大小：1MiB
MIN_FILE_SIZE=$((1 * 1024 * 1024))

# 目标最大文件体积：1GiB
MAX_TARGET_SIZE=$((10 * 1024 * 1024 * 1024 / 10))

# 任何时长都按时长限制体积。每小时 300MiB 是最大值，不是目标下限。
# 超过这个上限就继续压；已经不超过上限的不再压。
MAX_MIB_PER_HOUR=300

# 目标体积，单位 MiB
MAX_TARGET_MB=$(awk -v s="$MAX_TARGET_SIZE" \
    'BEGIN {printf "%.2f", s/1024/1024}')

# 最近 7 天：604800 秒
SEVEN_DAYS_SECONDS=$((7000 * 24 * 3600))

# 每 3000 秒重新扫描
POLL_INTERVAL=3000000

# 预估收益低于 1MiB 不进入队列
MIN_EST_SAVED_MB="2.00"

# 普通视频实际至少节省 1MiB
MIN_SAVED_MB_THRESHOLD="1.00"

# 超大视频实际最少节省 10MiB
LARGE_MIN_SAVED_MB="10.00"

# 超大视频至少节省原始体积的 1%
LARGE_MIN_SAVED_RATIO="1.00"

# 最多五个压缩级别
MAX_PROFILE=5

# 文件稳定检查时间
FILE_STABLE_SECONDS=10

# ============================================================
# 二、持久化目录
# ============================================================

STATE_DIR="$HOME/Library/Caches/video_compress"

PROCESSED_DB="$STATE_DIR/compress_history_v3.db"

# 未改动文件的时长、分辨率和 HDR 标记。重扫按指纹复用，不另写日志。
PROBE_DB="$STATE_DIR/compress_probe_v1.db"

QUEUE_FILE="$STATE_DIR/video_compress_queue.tmp"

SORTED_QUEUE_FILE="$STATE_DIR/video_compress_queue.sorted.tmp"

LOCK_DIR="$STATE_DIR/video_compress.lock"

CURRENT_TEMP_FILE=""

# ============================================================
# 三、清理与退出处理
# ============================================================

# 压缩新建的文件不能留在原片旁边。替换失败或中途退出时删掉它。
discard_created_file() {

    local CREATED="$1"

    [[ -z "$CREATED" ]] && return 0

    rm -f "$CREATED"

    if [[ -e "$CREATED" ]]; then

        echo "❌ 新创建的文件删除失败，仍留在：$CREATED" >&2

        return 1
    fi

    return 0
}

# 删掉新建文件后，才忘掉它。删不掉就留着，退出时再清一次。
release_created_file() {

    local CREATED="$1"

    if ! discard_created_file "$CREATED"; then

        return 1
    fi

    if [[ "$CURRENT_TEMP_FILE" == "$CREATED" ]]; then

        CURRENT_TEMP_FILE=""
    fi

    return 0
}

# 上次被杀掉时，临时文件可能没来得及删。只清本脚本自己的压缩临时文件。
sweep_stale_created_files() {

    local ROOT="$1"
    local CREATED

    [[ -d "$ROOT" ]] || return 0

    while IFS= read -r -d '' CREATED; do

        discard_created_file "$CREATED" || true

    done < <(
        find "$ROOT" \
            -maxdepth 2 \
            -type f \
            -name '*_compressing_tmp*' \
            -print0
    )
}

cleanup() {

    if [[ -n "$CURRENT_TEMP_FILE" ]]; then
        discard_created_file "$CURRENT_TEMP_FILE" || true
        CURRENT_TEMP_FILE=""
    fi

    if [[ -n "$QUEUE_FILE" && -f "$QUEUE_FILE" ]]; then
        rm -f "$QUEUE_FILE"
    fi

    if [[ -n "$SORTED_QUEUE_FILE" && -f "$SORTED_QUEUE_FILE" ]]; then
        rm -f "$SORTED_QUEUE_FILE"
    fi

    # 只删除当前进程创建的锁
    if [[ -d "$LOCK_DIR" ]]; then

        if [[ -f "$LOCK_DIR/pid" ]]; then

            local LOCK_PID
            LOCK_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null)

            if [[ "$LOCK_PID" == "$$" ]]; then
                rm -rf "$LOCK_DIR"
            fi
        fi
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ============================================================
# 四、状态目录管理
#
# 这是本次重点修复部分。
#
# 所有数据库、队列文件操作之前，都必须先确保：
# 1. STATE_DIR 存在
# 2. 数据库文件存在
# 3. 数据库文件可写
#
# 如果运行过程中目录被意外删除，也会尝试重新创建。
# ============================================================

ensure_state() {

    if ! mkdir -p "$STATE_DIR" 2>/dev/null; then

        echo "❌ 无法创建状态目录：$STATE_DIR" >&2

        return 1
    fi

    if [[ -d "$PROCESSED_DB" ]]; then

        echo "❌ 数据库路径被目录占用：$PROCESSED_DB" >&2

        return 1
    fi

    if [[ ! -f "$PROCESSED_DB" ]]; then

        if ! touch "$PROCESSED_DB" 2>/dev/null; then

            echo "❌ 无法创建历史数据库：$PROCESSED_DB" >&2

            return 1
        fi
    fi

    if [[ ! -w "$STATE_DIR" ]]; then

        echo "❌ 状态目录不可写：$STATE_DIR" >&2

        return 1
    fi

    if [[ ! -w "$PROCESSED_DB" ]]; then

        echo "❌ 历史数据库不可写：$PROCESSED_DB" >&2

        return 1
    fi

    if [[ -d "$PROBE_DB" ]]; then

        echo "❌ 探测记录路径被目录占用：$PROBE_DB" >&2

        return 1
    fi

    if [[ ! -f "$PROBE_DB" ]]; then

        if ! touch "$PROBE_DB" 2>/dev/null; then

            echo "❌ 无法创建探测记录：$PROBE_DB" >&2

            return 1
        fi
    fi

    if [[ ! -w "$PROBE_DB" ]]; then

        echo "❌ 探测记录不可写：$PROBE_DB" >&2

        return 1
    fi

    return 0
}

# ============================================================
# 五、单实例锁
# ============================================================

acquire_lock() {

    ensure_state || return 1

    if mkdir "$LOCK_DIR" 2>/dev/null; then

        printf '%s\n' "$$" > "$LOCK_DIR/pid"

        echo "🔒 已取得运行锁"

        return 0
    fi

    # 锁已存在，检查原进程是否仍然运行
    if [[ -f "$LOCK_DIR/pid" ]]; then

        local OLD_PID

        OLD_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null)

        if [[ "$OLD_PID" =~ ^[0-9]+$ ]]; then

            if kill -0 "$OLD_PID" 2>/dev/null; then

                echo "⚠️ 已有压缩服务正在运行"
                echo "   进程 PID：$OLD_PID"
                echo "   本次启动取消"

                return 1
            fi
        fi
    fi

    # 锁文件存在，但对应进程已经不存在
    echo "⚠️ 检测到失效锁，尝试清理"

    rm -rf "$LOCK_DIR"

    if mkdir "$LOCK_DIR" 2>/dev/null; then

        printf '%s\n' "$$" > "$LOCK_DIR/pid"

        echo "🔒 已清理旧锁并取得运行锁"

        return 0
    fi

    echo "❌ 无法取得运行锁，请检查：$LOCK_DIR"

    return 1
}

# ============================================================
# 六、环境初始化
# ============================================================

init_environment() {

    local SCAN_ROOT

    for SCAN_ROOT in "${DOWNLOADS_DIR[@]}"; do

        if [[ ! -d "$SCAN_ROOT" ]]; then

            echo "❌ 监控目录不存在：$SCAN_ROOT"

            return 1
        fi

    done

    if ! command -v ffmpeg >/dev/null 2>&1; then

        echo "❌ 未安装 FFmpeg"

        return 1
    fi

    if ! command -v ffprobe >/dev/null 2>&1; then

        echo "❌ 未安装 FFprobe"

        return 1
    fi

    if ! ffmpeg -hide_banner -encoders 2>/dev/null |
        grep -q 'libx264'; then

        echo "❌ 当前 FFmpeg 不支持 libx264"

        return 1
    fi

    if ! ensure_state; then

        echo "❌ 状态目录初始化失败"

        return 1
    fi

    if ! acquire_lock; then

        return 1
    fi

    local SCAN_ROOT

    for SCAN_ROOT in "${DOWNLOADS_DIR[@]}"; do

        sweep_stale_created_files "$SCAN_ROOT"

    done

    return 0
}

# ============================================================
# 七、文件信息与指纹
# ============================================================

get_file_size() {

    stat -f "%z" "$1" 2>/dev/null
}

get_file_mtime() {

    stat -f "%m" "$1" 2>/dev/null
}

get_file_hash() {

    printf '%s' "$1" | md5 | awk '{print $NF}'
}

# 文件指纹：文件大小 + 修改时间
get_fingerprint() {

    local FILE="$1"

    local SIZE
    local MTIME

    SIZE=$(get_file_size "$FILE") || return 1

    MTIME=$(get_file_mtime "$FILE") || return 1

    [[ -z "$SIZE" || -z "$MTIME" ]] && return 1

    printf '%s:%s' "$SIZE" "$MTIME"
}

# 探测记录格式：
# PATH_HASH | FINGERPRINT | DURATION | HEIGHT | TRANSFER
# 同一路径只留当前指纹。文件没变就复用，不再调用 ffprobe。
probe_cache_get() {

    local FILE="$1"
    local FIELD="$2"
    local PATH_HASH
    local FINGERPRINT
    local VALUE

    [[ -f "$PROBE_DB" ]] || return 1

    PATH_HASH=$(get_file_hash "$FILE") || return 1

    FINGERPRINT=$(get_fingerprint "$FILE") || return 1

    VALUE=$(awk -F'|' \
        -v h="$PATH_HASH" \
        -v f="$FINGERPRINT" \
        -v field="$FIELD" '
        $1 == h && $2 == f {
            if (field == "duration") value=$3
            else if (field == "height") value=$4
            else if (field == "transfer") value=$5
        }
        END {
            if (value != "" && value != "-") print value
        }' "$PROBE_DB")

    [[ -n "$VALUE" ]] || return 1

    printf '%s' "$VALUE"
}

probe_cache_put() {

    local FILE="$1"
    local FIELD="$2"
    local VALUE="$3"
    local PATH_HASH
    local FINGERPRINT
    local OLD
    local DURATION="-"
    local HEIGHT="-"
    local TRANSFER="-"
    local TMP

    [[ -n "$VALUE" ]] || return 0

    if ! ensure_state; then

        return 1
    fi

    PATH_HASH=$(get_file_hash "$FILE") || return 1

    FINGERPRINT=$(get_fingerprint "$FILE") || return 1

    OLD=$(awk -F'|' \
        -v h="$PATH_HASH" \
        -v f="$FINGERPRINT" '
        $1 == h && $2 == f {
            print $3 "|" $4 "|" $5
            exit
        }' "$PROBE_DB")

    if [[ -n "$OLD" ]]; then

        DURATION=${OLD%%|*}
        HEIGHT=${OLD#*|}
        HEIGHT=${HEIGHT%%|*}
        TRANSFER=${OLD##*|}
    fi

    case "$FIELD" in

        duration) DURATION="$VALUE" ;;
        height) HEIGHT="$VALUE" ;;
        transfer) TRANSFER="$VALUE" ;;
        *) return 1 ;;
    esac

    TMP="$PROBE_DB.tmp"

    if ! awk -F'|' -v h="$PATH_HASH" '$1 != h' "$PROBE_DB" > "$TMP"; then

        rm -f "$TMP"

        return 1
    fi

    if ! printf '%s|%s|%s|%s|%s\n' \
        "$PATH_HASH" \
        "$FINGERPRINT" \
        "$DURATION" \
        "$HEIGHT" \
        "$TRANSFER" >> "$TMP"; then

        rm -f "$TMP"

        return 1
    fi

    if ! mv -f "$TMP" "$PROBE_DB"; then

        rm -f "$TMP"

        return 1
    fi

    return 0
}

# ============================================================
# 八、历史数据库管理
#
# 数据格式：
# PATH_HASH | PROFILE | STATUS | FINGERPRINT | TIME
#
# SUCCESS = 压缩成功
# NO_GAIN = 收益不足，没有替换
#
# 注意：
# 所有数据库读取和写入前都重新检查状态目录。
# ============================================================

get_last_profile() {

    local PATH_HASH="$1"
    local FINGERPRINT="$2"

    if ! ensure_state; then

        echo "❌ 无法读取历史数据库" >&2

        return 1
    fi

    awk -F'|' \
        -v h="$PATH_HASH" \
        -v f="$FINGERPRINT" '
        $1 == h && $4 == f &&
        ($3 == "SUCCESS" || $3 == "NO_GAIN") {

            if ($2 > max) {
                max=$2
            }
        }

        END {
            print max+0
        }' "$PROCESSED_DB"
}

# 替换成功后指纹会变。长片下一轮要接着上一档，不能从头再压 P1。
get_last_profile_for_path() {

    local PATH_HASH="$1"

    if ! ensure_state; then

        echo "❌ 无法读取历史数据库" >&2

        return 1
    fi

    awk -F'|' \
        -v h="$PATH_HASH" '
        $1 == h && ($3 == "SUCCESS" || $3 == "NO_GAIN") {

            if ($2 > max) {
                max=$2
            }
        }

        END {
            print max+0
        }' "$PROCESSED_DB"
}

has_profile_attempt() {

    local PATH_HASH="$1"
    local PROFILE="$2"
    local FINGERPRINT="$3"

    if ! ensure_state; then

        echo "❌ 无法检查历史记录" >&2

        return 2
    fi

    awk -F'|' \
        -v h="$PATH_HASH" \
        -v p="$PROFILE" \
        -v f="$FINGERPRINT" '
        $1 == h && $2 == p && $4 == f {
            found=1
        }

        END {
            exit !found
        }' "$PROCESSED_DB"

    local RESULT=$?

    # 0 = 已尝试
    # 1 = 未尝试
    # 2 = 数据库访问异常

    return "$RESULT"
}

record_attempt() {

    local FILE="$1"
    local PROFILE="$2"
    local STATUS="$3"
    local FINGERPRINT="$4"

    if ! ensure_state; then

        echo "❌ 无法写入历史数据库" >&2

        return 1
    fi

    local PATH_HASH

    PATH_HASH=$(get_file_hash "$FILE") || return 1

    if ! printf '%s|%s|%s|%s|%s\n' \
        "$PATH_HASH" \
        "$PROFILE" \
        "$STATUS" \
        "$FINGERPRINT" \
        "$(date +%s)" >> "$PROCESSED_DB"; then

        echo "❌ 历史记录写入失败：$FILE" >&2

        return 1
    fi

    return 0
}

# ============================================================
# 九、文件时间检查
# ============================================================

is_within_seven_days() {

    local FILE="$1"

    local NOW
    local MTIME
    local AGE

    NOW=$(date +%s)

    MTIME=$(get_file_mtime "$FILE")

    [[ -z "$MTIME" ]] && return 1

    AGE=$((NOW - MTIME))

    (( AGE >= 0 && AGE <= SEVEN_DAYS_SECONDS ))
}

# ============================================================
# 十、视频元数据
# ============================================================

get_video_height() {

    local CACHED
    local HEIGHT

    if CACHED=$(probe_cache_get "$1" height); then

        printf '%s\n' "$CACHED"

        return 0
    fi

    HEIGHT=$(ffprobe \
        -v error \
        -select_streams v:0 \
        -show_entries stream=height \
        -of default=noprint_wrappers=1:nokey=1 \
        "$1" 2>/dev/null | head -n 1)

    probe_cache_put "$1" height "$HEIGHT" || true

    printf '%s\n' "$HEIGHT"
}

get_video_duration() {

    local CACHED
    local DURATION

    if CACHED=$(probe_cache_get "$1" duration); then

        printf '%s\n' "$CACHED"

        return 0
    fi

    DURATION=$(ffprobe \
        -v error \
        -show_entries format=duration \
        -of default=noprint_wrappers=1:nokey=1 \
        "$1" 2>/dev/null | head -n 1)

    probe_cache_put "$1" duration "$DURATION" || true

    printf '%s\n' "$DURATION"
}

# 容器写的时长可能长于实际音视频包。按最后一个包的结束时间减去起始时间。
get_stream_content_span() {

    local FILE="$1"
    local STREAM="$2"
    local START
    local END
    local PACKETS

    START=$(ffprobe \
        -v error \
        -select_streams "$STREAM" \
        -show_entries stream=start_time \
        -of default=noprint_wrappers=1:nokey=1 \
        "$FILE" 2>/dev/null | head -n 1)

    PACKETS=$(ffprobe \
        -v error \
        -read_intervals 90% \
        -select_streams "$STREAM" \
        -show_entries packet=pts_time,duration_time \
        -of csv=p=0 \
        "$FILE" 2>/dev/null)

    if [[ -z "$PACKETS" ]]; then

        PACKETS=$(ffprobe \
            -v error \
            -select_streams "$STREAM" \
            -show_entries packet=pts_time,duration_time \
            -of csv=p=0 \
            "$FILE" 2>/dev/null)
    fi

    END=$(printf '%s\n' "$PACKETS" | awk -F',' '
        $1 != "" && $1 != "N/A" {
            pts = $1 + 0
            dur = ($2 == "" || $2 == "N/A") ? 0 : $2 + 0
            end = pts + dur
            if (!seen || end > max) {
                max = end
                seen = 1
            }
        }
        END {
            if (seen) printf "%.6f", max
        }')

    [[ -z "$END" ]] && return 1

    if [[ -z "$START" || "$START" == "N/A" ]]; then

        START=0
    fi

    awk -v end="$END" -v start="$START" '
        BEGIN {
            span = end - start
            if (span > 0) printf "%.6f\n", span
        }'
}

get_content_duration() {

    local FILE="$1"
    local VIDEO_SPAN
    local AUDIO_SPAN
    local CONTENT

    VIDEO_SPAN=$(get_stream_content_span "$FILE" "v:0" || true)

    AUDIO_SPAN=$(get_stream_content_span "$FILE" "a:0" || true)

    CONTENT=$(awk -v v="${VIDEO_SPAN:-0}" -v a="${AUDIO_SPAN:-0}" '
        BEGIN {
            max = 0
            if (v > max) max = v
            if (a > max) max = a
            if (max > 0) printf "%.6f", max
        }')

    if [[ -n "$CONTENT" ]]; then

        printf '%s\n' "$CONTENT"

        return 0
    fi

    get_video_duration "$FILE"
}

format_duration() {

    local DURATION="$1"

    if [[ -z "$DURATION" ]]; then

        printf '%s' "未知"

        return 0
    fi

    awk -v d="$DURATION" '
        BEGIN {
            if (d <= 0) {
                print "未知"
                exit
            }
            h = int(d / 3600)
            m = int((d % 3600) / 60)
            s = int(d % 60)
            if (h > 0) {
                printf "%d小时%d分%d秒", h, m, s
            } else if (m > 0) {
                printf "%d分%d秒", m, s
            } else {
                printf "%d秒", s
            }
        }'
}

long_movie_target_bytes() {

    local DURATION="$1"

    awk -v d="$DURATION" -v mb="$MAX_MIB_PER_HOUR" '
        BEGIN {
            if (d <= 0) {
                print 0
                exit
            }
            printf "%.0f", d / 3600 * mb * 1024 * 1024
        }'
}

# 任何时长：体积大于“时长 × 每小时 350MiB”这个最大值，就要继续压。
is_over_duration_max() {

    local FILE="$1"
    local SIZE="$2"
    local DURATION
    local TARGET

    DURATION=$(get_video_duration "$FILE")

    [[ -z "$DURATION" ]] && return 1

    if ! awk -v d="$DURATION" 'BEGIN { exit !(d > 0) }'; then

        return 1
    fi

    TARGET=$(long_movie_target_bytes "$DURATION")

    [[ -z "$TARGET" || "$TARGET" -le 0 ]] && return 1

    (( SIZE > TARGET ))
}

duration_max_bytes() {

    local FILE="$1"
    local DURATION

    DURATION=$(get_video_duration "$FILE")

    [[ -z "$DURATION" ]] && return 1

    long_movie_target_bytes "$DURATION"
}

get_video_transfer() {

    local CACHED
    local TRANSFER

    if CACHED=$(probe_cache_get "$1" transfer); then

        printf '%s\n' "$CACHED"

        return 0
    fi

    TRANSFER=$(ffprobe \
        -v error \
        -select_streams v:0 \
        -show_entries stream=color_transfer \
        -of default=noprint_wrappers=1:nokey=1 \
        "$1" 2>/dev/null | head -n 1)

    # SDR 片的 color_transfer 经常是空的。空值也记下来，重扫才不会再探一次。
    if [[ -z "$TRANSFER" ]]; then

        TRANSFER="unknown"
    fi

    probe_cache_put "$1" transfer "$TRANSFER" || true

    printf '%s\n' "$TRANSFER"
}

is_hdr_video() {

    local TRANSFER

    TRANSFER=$(get_video_transfer "$1")

    case "$TRANSFER" in

        smpte2084|arib-std-b67)

            return 0
            ;;

        *)

            return 1
            ;;

    esac
}

# ============================================================
# 十一、估算压缩收益
#
# 预估节省就是当前体积超出“时长 × 每小时 350MiB”上限的部分。
# 只用于排队排序，不是真实编码结果。
# ============================================================

calculate_est_saved_mb() {

    local FILE="$1"

    local SIZE
    local DURATION
    local TARGET

    SIZE=$(get_file_size "$FILE")

    [[ -z "$SIZE" || "$SIZE" -le 0 ]] && {

        echo "0.00"

        return
    }

    DURATION=$(get_video_duration "$FILE")

    [[ -z "$DURATION" ]] && {

        echo "0.00"

        return
    }

    TARGET=$(long_movie_target_bytes "$DURATION")

    [[ -z "$TARGET" || "$TARGET" -le 0 ]] && {

        echo "0.00"

        return
    }

    awk -v sz="$SIZE" -v target="$TARGET" '
        BEGIN {
            if (sz <= target) {
                print "0.00"
                exit
            }
            printf "%.2f", (sz - target) / 1024 / 1024
        }'
}

# ============================================================
# 十二、压缩级别配置
# ============================================================

get_profile_settings() {

    local PROFILE="$1"

    case "$PROFILE" in

        1)

            PROFILE_CRF=36
            PROFILE_HEIGHT=720
            PROFILE_NAME="P1 标准压缩"

            ;;

        2)

            PROFILE_CRF=38
            PROFILE_HEIGHT=720
            PROFILE_NAME="P2 加强压缩"

            ;;

        3)

            PROFILE_CRF=40
            PROFILE_HEIGHT=720
            PROFILE_NAME="P3 深度压缩"

            ;;

        4)

            PROFILE_CRF=38
            PROFILE_HEIGHT=540
            PROFILE_NAME="P4 体积优先"

            ;;

        5)

            PROFILE_CRF=40
            PROFILE_HEIGHT=540
            PROFILE_NAME="P5 最终压缩"

            ;;

        *)

            return 1
            ;;

    esac
}

# ============================================================
# 十三、路径编码
# ============================================================

encode_path() {

    printf '%s' "$1" | base64 | tr -d '\n'
}

decode_path() {

    printf '%s' "$1" | base64 -D 2>/dev/null
}

# ============================================================
# 十四、实际压缩引擎
# ============================================================

process_video() {

    local FILE="$1"
    local EST_SAVED_MB="$2"

    [[ ! -f "$FILE" ]] && return 1

    if ! ensure_state; then

        echo "❌ 状态目录异常，无法处理视频"

        return 1
    fi

    local PATH_HASH
    local SIZE
    local FINGERPRINT
    local LAST_PROFILE
    local START_PROFILE

    PATH_HASH=$(get_file_hash "$FILE") || return 1

    SIZE=$(get_file_size "$FILE")

    [[ -z "$SIZE" || "$SIZE" -le 0 ]] && return 1

    FINGERPRINT=$(get_fingerprint "$FILE") || return 1

    LAST_PROFILE=$(get_last_profile "$PATH_HASH" "$FINGERPRINT") || return 1

    local LONG_ROUND=0
    local STOP_SIZE="$MAX_TARGET_SIZE"
    local PATH_PROFILE

    local DURATION_MAX

    DURATION_MAX=$(duration_max_bytes "$FILE") || DURATION_MAX=""

    if [[ -n "$DURATION_MAX" && "$DURATION_MAX" -gt 0 ]]; then

        STOP_SIZE="$DURATION_MAX"
    fi

    if is_over_duration_max "$FILE" "$SIZE"; then

        LONG_ROUND=1

        PATH_PROFILE=$(get_last_profile_for_path "$PATH_HASH") || return 1

        if (( PATH_PROFILE > LAST_PROFILE )); then

            LAST_PROFILE=$PATH_PROFILE
        fi
    fi

    START_PROFILE=$((LAST_PROFILE + 1))

    if (( START_PROFILE > MAX_PROFILE )); then

        echo "⏭ 已达到最大压缩级别，跳过：$(basename "$FILE")"

        return 0
    fi

    # 已经不超过“每小时 350MiB”这个最大值，不再压。
    if (( LONG_ROUND == 0 && SIZE <= STOP_SIZE )); then

        return 0
    fi

    # HDR 保护
    if is_hdr_video "$FILE"; then

        echo "⏭ 检测到 HDR 视频，为保护画质暂不转换：$(basename "$FILE")"

        return 0
    fi

    # 文件稳定性检查
    local NOW
    local MTIME

    NOW=$(date +%s)

    MTIME=$(get_file_mtime "$FILE")

    [[ -z "$MTIME" ]] && return 1

    if (( NOW - MTIME < FILE_STABLE_SECONDS )); then

        echo "⏳ 文件尚未稳定：$(basename "$FILE")"

        return 1
    fi

    local IS_LARGE=0

    if (( SIZE > MAX_TARGET_SIZE || LONG_ROUND == 1 )); then

        IS_LARGE=1
    fi

    local ORIG_MB

    ORIG_MB=$(awk -v s="$SIZE" \
        'BEGIN {printf "%.2f", s/1024/1024}')

    local SHOW_DURATION

    SHOW_DURATION=$(format_duration "$(get_video_duration "$FILE")")

    echo ""
    echo "================================================"
    echo "🎬 视频：$(basename "$FILE")"
    echo "⏱ 时长：${SHOW_DURATION}"
    echo "📦 当前体积：${ORIG_MB} MiB"
    echo "🎯 体积上限：$(awk -v s="$STOP_SIZE" 'BEGIN {printf "%.2f", s/1024/1024}') MiB"
    echo "📊 预估节省：${EST_SAVED_MB} MiB"
    echo "📍 起始压缩级别：P${START_PROFILE}"

    if (( IS_LARGE == 1 )); then

        echo "🔥 超大文件：达到目标前允许多级连续压缩"

    else

        echo "📌 普通文件：压缩一次后根据实际收益决定是否替换"

    fi

    echo "================================================"

    local PROFILE

    for ((PROFILE=START_PROFILE; PROFILE<=MAX_PROFILE; PROFILE++)); do

        [[ ! -f "$FILE" ]] && return 1

        if ! ensure_state; then

            echo "❌ 状态目录异常，中止本次压缩"

            return 1
        fi

        SIZE=$(get_file_size "$FILE")

        [[ -z "$SIZE" || "$SIZE" -le 0 ]] && return 1

        # 首档必须执行。
        # 后续档位只有在文件仍然超过目标时才执行。
        if (( PROFILE > START_PROFILE && SIZE <= STOP_SIZE )); then

            echo "✅ 已达到目标体积，停止继续压缩"

            break
        fi

        FINGERPRINT=$(get_fingerprint "$FILE") || return 1

        # 检查该版本、该级别是否已经尝试过
        has_profile_attempt "$PATH_HASH" "$PROFILE" "$FINGERPRINT"

        local ATTEMPT_RESULT=$?

        if (( ATTEMPT_RESULT == 2 )); then

            echo "❌ 历史数据库读取失败，中止压缩"

            return 1
        fi

        if (( ATTEMPT_RESULT == 0 )); then

            echo "⏭ 当前文件指纹已经尝试过 P${PROFILE}"

            continue
        fi

        get_profile_settings "$PROFILE" || break

        local TEMP_FILE
        local FILE_HASH
        local EXT

        FILE_HASH=$(printf '%s' "$FILE" | md5 | awk '{print $NF}')

        EXT="${FILE##*.}"

        EXT=$(printf '%s' "$EXT" | tr '[:upper:]' '[:lower:]')

        TEMP_FILE="${FILE%/*}/.${FILE##*/}.${FILE_HASH}_compressing_tmp.${EXT}"

        rm -f "$TEMP_FILE"

        CURRENT_TEMP_FILE="$TEMP_FILE"

        echo ""
        echo "-----------------------------------------------"
        echo "⚙️ 压缩级别：${PROFILE_NAME}"
        echo "🎚 CRF：${PROFILE_CRF}"
        echo "📐 最高分辨率：${PROFILE_HEIGHT}P"
        echo "-----------------------------------------------"

        # ----------------------------------------------------
        # FFmpeg 编码
        # ----------------------------------------------------

        if ! ffmpeg \
            -y \
            -hide_banner \
            -loglevel error \
            -nostdin \
            -i "$FILE" \
            -map 0:v:0 \
            -map '0:a?' \
            -sn \
            -vf "scale=w='if(gt(ih,${PROFILE_HEIGHT}),-2,2*trunc(iw/2))':h='if(gt(ih,${PROFILE_HEIGHT}),${PROFILE_HEIGHT},2*trunc(ih/2))'" \
            -c:v libx264 \
            -preset faster \
            -crf "$PROFILE_CRF" \
            -pix_fmt yuv420p \
            -c:a aac \
            -b:a 96k \
            -map_metadata 0 \
            -map_chapters 0 \
            "$TEMP_FILE"; then

            echo "❌ FFmpeg 编码失败"
            echo "🛡 原始视频保持不变"

            release_created_file "$TEMP_FILE" || true

            return 1
        fi

        # ----------------------------------------------------
        # 输出文件检查
        # ----------------------------------------------------

        if [[ ! -s "$TEMP_FILE" ]]; then

            echo "❌ 输出文件为空"

            release_created_file "$TEMP_FILE" || true

            return 1
        fi

        local NEW_SIZE

        NEW_SIZE=$(get_file_size "$TEMP_FILE")

        if [[ -z "$NEW_SIZE" || "$NEW_SIZE" -le 0 ]]; then

            echo "❌ 无法读取输出文件大小"

            release_created_file "$TEMP_FILE" || true

            return 1
        fi

        # ----------------------------------------------------
        # 输出视频时长检查
        # ----------------------------------------------------

        local OLD_DURATION
        local NEW_DURATION

        OLD_DURATION=$(get_content_duration "$FILE")

        NEW_DURATION=$(get_content_duration "$TEMP_FILE")

        if [[ -n "$OLD_DURATION" && -n "$NEW_DURATION" ]]; then

            if ! awk -v old="$OLD_DURATION" -v new="$NEW_DURATION" '
                BEGIN {

                    if (old <= 0 || new <= 0 || new < old * 0.95) {

                        exit 1
                    }
                }'; then

                echo "❌ 输出视频时长异常，拒绝替换原文件"
                echo "   原片实际时长：$(format_duration "$OLD_DURATION")"
                echo "   输出实际时长：$(format_duration "$NEW_DURATION")"

                release_created_file "$TEMP_FILE" || true

                return 1
            fi
        fi

        # ----------------------------------------------------
        # 实际收益计算
        # ----------------------------------------------------

        local SAVED_MB
        local SAVED_RATIO
        local NEW_MB

        SAVED_MB=$(awk \
            -v old="$SIZE" \
            -v new="$NEW_SIZE" \
            'BEGIN {printf "%.2f", (old-new)/1024/1024}')

        SAVED_RATIO=$(awk \
            -v old="$SIZE" \
            -v new="$NEW_SIZE" \
            'BEGIN {

                if (old > 0) {

                    printf "%.2f", (old-new)/old*100

                } else {

                    print "0"
                }
            }')

        NEW_MB=$(awk -v s="$NEW_SIZE" \
            'BEGIN {printf "%.2f", s/1024/1024}')

        echo "📦 原始体积：${ORIG_MB} MiB"
        echo "📦 新文件体积：${NEW_MB} MiB"
        echo "💾 实际节省：${SAVED_MB} MiB"
        echo "📉 压缩比例：${SAVED_RATIO}%"

        # ----------------------------------------------------
        # 收益门槛
        # ----------------------------------------------------

        local ACCEPT=1

        if (( IS_LARGE == 1 )); then

            if ! awk \
                -v saved="$SAVED_MB" \
                -v ratio="$SAVED_RATIO" \
                -v minmb="$LARGE_MIN_SAVED_MB" \
                -v minratio="$LARGE_MIN_SAVED_RATIO" '
                BEGIN {

                    if (saved < minmb || ratio < minratio) {

                        exit 1
                    }
                }'; then

                ACCEPT=0
            fi

        else

            if ! awk \
                -v saved="$SAVED_MB" \
                -v minmb="$MIN_SAVED_MB_THRESHOLD" '
                BEGIN {

                    if (saved < minmb) {

                        exit 1
                    }
                }'; then

                ACCEPT=0
            fi
        fi

        # ----------------------------------------------------
        # 收益不足
        # ----------------------------------------------------

        if (( ACCEPT == 0 )); then

            echo "⚠️ 本级别实际收益不足，放弃替换"

            release_created_file "$TEMP_FILE" || true

            if ! record_attempt \
                "$FILE" \
                "$PROFILE" \
                "NO_GAIN" \
                "$FINGERPRINT"; then

                echo "❌ 无法保存本次压缩记录"

                return 1
            fi

            if (( IS_LARGE == 1 )); then

                echo "➡️ 超大视频继续尝试下一级压缩"

                continue

            else

                echo "⏭ 普通视频结束处理"

                return 0
            fi
        fi

        # ----------------------------------------------------
        # 替换前再次检查原文件
        # ----------------------------------------------------

        if [[ ! -f "$FILE" ]]; then

            echo "❌ 原始视频已经消失，取消替换"

            release_created_file "$TEMP_FILE" || true

            return 1
        fi

        if [[ "$(get_fingerprint "$FILE")" != "$FINGERPRINT" ]]; then

            echo "⚠️ 原始文件发生变化，取消替换"

            release_created_file "$TEMP_FILE" || true

            return 1
        fi

        # ----------------------------------------------------
        # 安全替换
        # ----------------------------------------------------

        if mv -f "$TEMP_FILE" "$FILE"; then

            CURRENT_TEMP_FILE=""

            local NEW_FINGERPRINT

            NEW_FINGERPRINT=$(get_fingerprint "$FILE") || return 1

            if ! record_attempt \
                "$FILE" \
                "$PROFILE" \
                "SUCCESS" \
                "$NEW_FINGERPRINT"; then

                echo "⚠️ 视频已经替换成功，但历史记录写入失败"
                echo "⚠️ 下次扫描可能无法正确识别本次压缩级别"

                return 1
            fi

            echo ""
            echo "✅ 第 ${PROFILE} 级压缩成功"
            echo "💾 节省空间：${SAVED_MB} MiB"

            SIZE=$(get_file_size "$FILE")

            if (( SIZE <= STOP_SIZE )); then

                echo "🎉 视频已经达到目标体积"

                return 0
            fi

            echo "⚠️ 压缩后仍然超过目标体积"

            IS_LARGE=1

            ORIG_MB=$(awk -v s="$SIZE" \
                'BEGIN {printf "%.2f", s/1024/1024}')

            echo "➡️ 当前体积：${ORIG_MB} MiB"
            echo "➡️ 自动进入下一级压缩"

        else

            echo "❌ 替换失败，保留原文件"

            if ! release_created_file "$TEMP_FILE"; then

                echo "❌ 新创建的压缩文件还在，没有删掉"

                return 1
            fi

            echo "🗑 已删除新创建的压缩文件"

            return 1
        fi

    done

    # ========================================================
    # 最终结果
    # ========================================================

    SIZE=$(get_file_size "$FILE")

    if [[ -n "$SIZE" ]] && (( SIZE > STOP_SIZE )); then

        local FINAL_MB

        FINAL_MB=$(awk -v s="$SIZE" \
            'BEGIN {printf "%.2f", s/1024/1024}')

        echo ""
        echo "⚠️ 已完成全部五级压缩"
        echo "📦 最终体积：${FINAL_MB} MiB"
        echo "⚠️ 仍然超过目标体积"
        echo "🛡 为避免无限降低画质，停止继续压缩"
    fi

    if [[ -n "$CURRENT_TEMP_FILE" ]]; then

        release_created_file "$CURRENT_TEMP_FILE" || true
    fi

    return 0
}

# ============================================================
# 十五、扫描和任务队列
# ============================================================

scan_videos() {

    if ! ensure_state; then

        echo "❌ 扫描失败：状态目录不可用"

        return 1
    fi

    # 上一轮若留下压缩临时文件，开扫前清掉。正在编码的文件这时还不存在。
    local SCAN_ROOT

    for SCAN_ROOT in "${DOWNLOADS_DIR[@]}"; do

        sweep_stale_created_files "$SCAN_ROOT"

    done

    local QUEUE_COUNT=0

    # 每轮扫描重新创建队列
    if ! : > "$QUEUE_FILE"; then

        echo "❌ 无法创建任务队列：$QUEUE_FILE"

        return 1
    fi

    echo ""
    echo "🔍 正在扫描最近 7 天的视频：${DOWNLOADS_DIR[*]}"

    while IFS= read -r -d '' FILE; do

        [[ ! -f "$FILE" ]] && continue

        # 跳过压缩中间文件
        [[ "$FILE" == *"_compressing_tmp"* ]] && continue

        # 最近七天
        is_within_seven_days "$FILE" || continue

        local SIZE

        SIZE=$(get_file_size "$FILE")

        [[ -z "$SIZE" || "$SIZE" -lt "$MIN_FILE_SIZE" ]] && continue

        local PATH_HASH
        local FINGERPRINT
        local LAST_PROFILE
        local NEXT_PROFILE

        PATH_HASH=$(get_file_hash "$FILE") || continue

        FINGERPRINT=$(get_fingerprint "$FILE") || continue

        # 已经不超过每小时 350MiB 上限的，不再入队。时长按指纹复用。
        if ! is_over_duration_max "$FILE" "$SIZE"; then

            continue
        fi

        # HDR 视频不进入队列
        if is_hdr_video "$FILE"; then

            continue
        fi

        LAST_PROFILE=$(get_last_profile "$PATH_HASH" "$FINGERPRINT") || {

            echo "❌ 读取历史记录失败：$(basename "$FILE")"

            return 1
        }

        local PATH_PROFILE

        # 替换成功后指纹会变。仍超上限的，接着这个路径上一次的档位。
        PATH_PROFILE=$(get_last_profile_for_path "$PATH_HASH") || {

            echo "❌ 读取历史记录失败：$(basename "$FILE")"

            return 1
        }

        if (( PATH_PROFILE > LAST_PROFILE )); then

            LAST_PROFILE=$PATH_PROFILE
        fi

        NEXT_PROFILE=$((LAST_PROFILE + 1))

        # 五级全部完成
        if (( NEXT_PROFILE > MAX_PROFILE )); then

            continue
        fi

        # 获取预估收益
        local EST_SAVED_MB

        EST_SAVED_MB=$(calculate_est_saved_mb "$FILE")

        # 超过时长上限的视频继续入队。预估收益偏低时仍保留，避免卡在上限之上。
        if ! awk -v est="$EST_SAVED_MB" \
            -v min="$MIN_EST_SAVED_MB" '
            BEGIN {
                exit !(est >= min)
            }'; then

            EST_SAVED_MB="$MIN_EST_SAVED_MB"
        fi

        # 当前指纹已经尝试过的级别不重复入队
        has_profile_attempt \
            "$PATH_HASH" \
            "$NEXT_PROFILE" \
            "$FINGERPRINT"

        local ATTEMPT_RESULT=$?

        if (( ATTEMPT_RESULT == 2 )); then

            echo "❌ 检查压缩历史失败：$(basename "$FILE")"

            return 1
        fi

        if (( ATTEMPT_RESULT == 0 )); then

            continue
        fi

        local ENCODED_PATH

        ENCODED_PATH=$(encode_path "$FILE")

        if ! printf '%s|%s\n' \
            "$EST_SAVED_MB" \
            "$ENCODED_PATH" >> "$QUEUE_FILE"; then

            echo "❌ 写入任务队列失败"

            return 1
        fi

        QUEUE_COUNT=$((QUEUE_COUNT + 1))

    done < <(
        find "${DOWNLOADS_DIR[@]}" \
            -maxdepth 2 \
            -type f \
            \( \
                -iname "*.mp4" \
                -o -iname "*.mov" \
                -o -iname "*.mkv" \
            \) \
            -print0
    )

    echo "📊 本轮有效任务：${QUEUE_COUNT} 个"

    return 0
}

# ============================================================
# 十六、任务调度
# ============================================================

run_scheduler() {

    if ! ensure_state; then

        echo "❌ 调度失败：状态目录不可用"

        return 1
    fi

    if [[ ! -f "$QUEUE_FILE" ]]; then

        echo "❌ 任务队列不存在：$QUEUE_FILE"

        return 1
    fi

    local TASK_COUNT

    TASK_COUNT=$(wc -l < "$QUEUE_FILE" | tr -d ' ')

    if [[ -z "$TASK_COUNT" || "$TASK_COUNT" -eq 0 ]]; then

        echo "ℹ️ 没有符合条件的视频"

        return 0
    fi

    echo ""
    echo "⚖️ 正在按预估节省空间排序..."

    if ! LC_ALL=C sort \
        -t '|' \
        -k1,1nr \
        "$QUEUE_FILE" > "$SORTED_QUEUE_FILE"; then

        echo "❌ 任务排序失败"

        return 1
    fi

    if ! mv -f "$SORTED_QUEUE_FILE" "$QUEUE_FILE"; then

        echo "❌ 无法更新排序后的任务队列"

        return 1
    fi

    echo ""
    echo "📋 本轮压缩任务："

    while IFS='|' read -r EST ENCODED; do

        [[ -z "$ENCODED" ]] && continue

        local FILE

        FILE=$(decode_path "$ENCODED")

        [[ -z "$FILE" ]] && continue

        printf "🔥 [时长：%s] [预估节省：%8s MiB] -> %s\n" \
            "$(format_duration "$(get_video_duration "$FILE")")" \
            "$EST" "$FILE"

    done < "$QUEUE_FILE"

    echo ""
    echo "================================================"
    echo "🚀 开始执行压缩任务"
    echo "================================================"

    while IFS='|' read -r EST ENCODED; do

        [[ -z "$ENCODED" ]] && continue

        local FILE

        FILE=$(decode_path "$ENCODED")

        [[ -z "$FILE" || ! -f "$FILE" ]] && continue

        # 每个任务开始前重新确认状态目录
        if ! ensure_state; then

            echo "❌ 状态目录异常，停止本轮任务"

            return 1
        fi

        process_video "$FILE" "$EST"

    done < "$QUEUE_FILE"

    rm -f "$QUEUE_FILE"

    return 0
}

# ============================================================
# 十七、主程序
# ============================================================

if ! init_environment; then

    echo "❌ 视频压缩服务初始化失败，程序退出"

    exit 1
fi

echo ""
echo "================================================"
echo "🚀 智能视频压缩服务 V2.1 已启动"
echo "================================================"
echo ""
echo "📂 监控目录：${DOWNLOADS_DIR[*]}"
echo "💾 历史数据库：$PROCESSED_DB"
echo "🎯 体积上限：每小时 ${MAX_MIB_PER_HOUR} MiB"
echo "📅 扫描范围：最近 7 天"
echo "⏰ 轮询间隔：${POLL_INTERVAL} 秒"
echo ""
echo "📐 压缩级别："
echo "   P1: CRF36 / 720P"
echo "   P2: CRF38 / 720P"
echo "   P3: CRF40 / 720P"
echo "   P4: CRF38 / 540P"
echo "   P5: CRF40 / 540P"
echo ""
echo "📊 预估收益门槛：${MIN_EST_SAVED_MB} MiB"
echo "💾 普通视频实际收益门槛：${MIN_SAVED_MB_THRESHOLD} MiB"
echo "💾 超大视频实际收益门槛：${LARGE_MIN_SAVED_MB} MiB"
echo "📉 超大视频最低压缩比例：${LARGE_MIN_SAVED_RATIO}%"
echo ""
echo "🛡 HDR 视频保护：开启"
echo "🛡 原文件安全替换：开启"
echo "🔒 单实例运行锁：开启"
echo "🔄 状态目录自动恢复：开启"
echo "================================================"

while true; do

    echo ""
    echo "------------------------------------------------"
    echo "🔍 新一轮扫描：$(date '+%Y-%m-%d %H:%M:%S')"
    echo "------------------------------------------------"

    if ! ensure_state; then

        echo "❌ 状态目录异常，本轮跳过，等待下轮恢复"

        sleep "$POLL_INTERVAL"

        continue
    fi

    if scan_videos; then

        if ! run_scheduler; then

            echo "❌ 本轮任务调度发生错误"

        fi

    else

        echo "❌ 本轮扫描失败，不执行任务调度"

    fi

    rm -f "$QUEUE_FILE" "$SORTED_QUEUE_FILE"

    echo ""
    echo "☕ 本轮任务结束"
    echo "⏳ ${POLL_INTERVAL} 秒后重新扫描..."

    sleep "$POLL_INTERVAL"

done