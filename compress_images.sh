#!/bin/bash
# caffeinate -d -i -m -s bash ~/Documents/compress_images.sh
# macOS 批量图片转 WebP。静图压到不超过 512KB，直接删除已替换的原图。
# 已经生成的静图 WebP 如果还大于 512KB，会再压一轮。
# GIF 用 gif2webp 转成动态 WebP，保留动画
# 只处理过大的 GIF。小 GIF 保持原样，不转 WebP
# GIF 使用较快参数：-m 4，不用 -min_size。-m 6 -min_size 会让大 GIF 看起来像卡住
# 动态 WebP 这轮不重压，避免拆帧后丢掉背景和循环信息

# --- ⚙️ 配置区 ---
SEARCH_DIRS=("$HOME/Downloads" "$HOME/Pictures")
MIN_SIZE=51200 # 忽略小于 50KB 的文件
GIF_MIN_SIZE=10485760 # GIF 小于 10MB 不处理
STILL_MAX_BYTES=524288 # 静图 WebP 上限 512KB。写真到 1MB 以上视为压缩不足
STILL_MIN_QUALITY=35
EXTENSIONS=("jpg" "jpeg" "png" "tiff" "tif" "bmp" "gif" "webp")
COUNT_FILE="/tmp/img_compress_count_$$.txt"
SKIP_REPEAT_FILE="/tmp/img_compress_skip_repeat_$$.txt"
ANIM_SKIP_FILE="/tmp/img_compress_anim_skip_$$.txt"
# 已经确认 WebP 更大的原图。文件大小、修改时间和画质都没变时，下次不再重转。
SKIP_DIR="$HOME/Library/Caches/img_compress"
SKIP_DB="$SKIP_DIR/skip_larger_v2.txt"

# --- 🛠 初始化 ---

# 检查最佳工具：cwebp 是 WebP 官方工具，压缩率最高
if command -v cwebp >/dev/null 2>&1; then
    CONVERSION_TOOL="cwebp"
    echo "✅ Using cwebp for maximum compression."
elif command -v ffmpeg >/dev/null 2>&1; then
    CONVERSION_TOOL="ffmpeg"
    echo "⚠️ Using ffmpeg (Install 'brew install webp' for best results)."
else
    echo "Error: Neither cwebp nor ffmpeg is installed. Please install one of them."
    exit 1
fi

if command -v gif2webp >/dev/null 2>&1; then
    GIF_TOOL="gif2webp"
    echo "✅ Using gif2webp for animated GIF."
elif command -v ffmpeg >/dev/null 2>&1; then
    GIF_TOOL="ffmpeg"
    echo "⚠️ Using ffmpeg for GIF (Install 'brew install webp' for gif2webp)."
else
    GIF_TOOL=""
    echo "⚠️ GIF conversion unavailable: install gif2webp or ffmpeg."
fi

# 字节转人类可读
bytes_to_human() {
    local BYTES=$1
    if [ "$BYTES" -lt 1024 ]; then echo "${BYTES}B"; return; fi
    local KB=$(echo "scale=2; $BYTES/1024" | bc)
    if (( $(echo "$KB < 1024" | bc) )); then echo "${KB}KB"; return; fi
    local MB=$(echo "scale=2; $KB/1024" | bc)
    echo "${MB}MB"
}

skip_key() {
    printf '%s' "$1" | md5 | awk '{print $NF}'
}

skip_record_matches() {
    local FILE="$1"
    local QUALITY="$2"
    local KEY SIZE MTIME

    [ -f "$SKIP_DB" ] || return 1
    KEY=$(skip_key "$FILE")
    SIZE=$(stat -f%z "$FILE")
    MTIME=$(stat -f%m "$FILE")
    awk -F'|' -v k="$KEY" -v s="$SIZE" -v m="$MTIME" -v q="$QUALITY" '
        $1 == k && $2 == s && $3 == m && $4 == q { found=1 }
        END { exit found ? 0 : 1 }
    ' "$SKIP_DB"
}

remember_larger_webp() {
    local FILE="$1"
    local QUALITY="$2"
    local KEY SIZE MTIME TMP

    mkdir -p "$SKIP_DIR" || return 0
    KEY=$(skip_key "$FILE")
    SIZE=$(stat -f%z "$FILE")
    MTIME=$(stat -f%m "$FILE")
    TMP="$SKIP_DB.tmp"
    if [ -f "$SKIP_DB" ]; then
        awk -F'|' -v k="$KEY" '$1 != k' "$SKIP_DB" > "$TMP" || rm -f "$TMP"
    else
        : > "$TMP"
    fi
    printf '%s|%s|%s|%s\n' "$KEY" "$SIZE" "$MTIME" "$QUALITY" >> "$TMP"
    mv -f "$TMP" "$SKIP_DB"
}

note_repeated_skip() {
    local N=0
    [ -f "$SKIP_REPEAT_FILE" ] && N=$(cat "$SKIP_REPEAT_FILE")
    echo $((N + 1)) > "$SKIP_REPEAT_FILE"
}

# 截图扩展名可能是 jpeg/jpg，内容却是 HEIC。cwebp 读不了 HEIC。
is_heif_image() {
    file -b "$1" 2>/dev/null | grep -qiE 'HEIF|HEIC'
}

is_animated_webp() {
    webpinfo "$1" 2>/dev/null | grep -q 'Chunk ANIM '
}

still_quality_start() {
    local BYTES=$1
    if [ "$BYTES" -gt 10485760 ]; then
        echo 40
    elif [ "$BYTES" -gt 5242880 ]; then
        echo 45
    elif [ "$BYTES" -gt 1048576 ]; then
        echo 50
    else
        echo 55
    fi
}

encode_still() {
    local INPUT="$1"
    local OUTPUT="$2"
    local QUALITY="$3"

    if [ "$CONVERSION_TOOL" == "cwebp" ]; then
        cwebp -quiet -q "$QUALITY" -m 6 "$INPUT" -o "$OUTPUT" >/dev/null 2>&1
    else
        ffmpeg -y -v error -nostdin -i "$INPUT" \
            -c:v libwebp -q:v "$QUALITY" -compression_level 6 -lossless 0 "$OUTPUT" 2>/dev/null
    fi
}

# 从起始画质往下压，直到静图不超过 512KB，或降到最低画质。
compress_still_to_limit() {
    local INPUT="$1"
    local OUTPUT="$2"
    local SOURCE_SIZE="$3"
    local QUALITY
    local NEW_SIZE=0

    QUALITY=$(still_quality_start "$SOURCE_SIZE")
    rm -f "$OUTPUT"
    while :; do
        if ! encode_still "$INPUT" "$OUTPUT" "$QUALITY"; then
            return 1
        fi
        [ -f "$OUTPUT" ] || return 1
        NEW_SIZE=$(stat -f%z "$OUTPUT")
        if [ "$NEW_SIZE" -le "$STILL_MAX_BYTES" ] || [ "$QUALITY" -le "$STILL_MIN_QUALITY" ]; then
            echo "$QUALITY"
            return 0
        fi
        QUALITY=$((QUALITY - 5))
        if [ "$QUALITY" -lt "$STILL_MIN_QUALITY" ]; then
            QUALITY=$STILL_MIN_QUALITY
        fi
    done
}

note_anim_skip() {
    local N=0
    [ -f "$ANIM_SKIP_FILE" ] && N=$(cat "$ANIM_SKIP_FILE")
    echo $((N + 1)) > "$ANIM_SKIP_FILE"
}

echo "Looking for large images in: ${SEARCH_DIRS[*]}"
echo "Minimum size to process: $(bytes_to_human $MIN_SIZE)"
echo "GIF minimum size to process: $(bytes_to_human $GIF_MIN_SIZE)"
echo "Still WebP size limit: $(bytes_to_human $STILL_MAX_BYTES)"
echo "⚠️ Warning: Original files will be DELETED permanently (not moved to Trash)."

# 构建 find 命令的 -name 参数
FIND_ARGS=()
for ext in "${EXTENSIONS[@]}"; do
    FIND_ARGS+=( -iname "*.$ext" -o )
done
unset 'FIND_ARGS[${#FIND_ARGS[@]}-1]'

# 创建2个月前的时间戳参考文件
REF_TIME="/tmp/img_ref_time"
touch -t "$(date -v-14400H +%Y%m%d%H%M.%S)" "$REF_TIME"

# 清掉上次中断留下的临时文件，原图不动
for DIR in "${SEARCH_DIRS[@]}"; do
    [ -d "$DIR" ] || continue
    find "$DIR" -type f \( -name '*.webp_compressing_tmp.webp' -o -name '.*.heic_decode_tmp.png' \) -delete
done

# 扫描文件
TOTAL_SAVED=0
echo 0 > "$SKIP_REPEAT_FILE"
echo 0 > "$ANIM_SKIP_FILE"
for DIR in "${SEARCH_DIRS[@]}"; do
    if [ ! -d "$DIR" ]; then echo "Warning: Directory not found: $DIR"; continue; fi

    # 仅查找过去2个月新增的文件
    find "$DIR" -type f -newer "$REF_TIME" -size +${MIN_SIZE}c \( "${FIND_ARGS[@]}" \) -print0 | while IFS= read -r -d '' FILE; do
        
        ORIGINAL_SIZE=$(stat -f%z "$FILE")
        EXT=$(printf '%s' "${FILE##*.}" | tr '[:upper:]' '[:lower:]')
        BASENAME="${FILE%.*}"
        WEBP_FILE="${BASENAME}.webp"
        TMP_FILE="${BASENAME}.webp_compressing_tmp.webp"

        # 已有静图 WebP：超过 512KB 就再压。动态 WebP 先留着。
        if [ "$EXT" = "webp" ]; then
            if is_animated_webp "$FILE"; then
                note_anim_skip
                continue
            fi
            if [ "$ORIGINAL_SIZE" -le "$STILL_MAX_BYTES" ]; then
                continue
            fi
            QUALITY="still-512k"
            if skip_record_matches "$FILE" "$QUALITY"; then
                note_repeated_skip
                continue
            fi
            echo "Recompressing still WebP: $(basename "$FILE") [$(bytes_to_human $ORIGINAL_SIZE)] ..."
            rm -f "$TMP_FILE"
            if ! USED_QUALITY=$(compress_still_to_limit "$FILE" "$TMP_FILE" "$ORIGINAL_SIZE"); then
                echo "❌ Error: Conversion failed."
                rm -f "$TMP_FILE"
                continue
            fi
            NEW_SIZE=$(stat -f%z "$TMP_FILE")
            if [ "$NEW_SIZE" -lt 100 ]; then
                echo "❌ WebP output is too small. Original kept."
                rm -f "$TMP_FILE"
            elif [ "$NEW_SIZE" -ge "$ORIGINAL_SIZE" ]; then
                echo "⏭ Recompress was not smaller ($(bytes_to_human $NEW_SIZE)). Original kept."
                rm -f "$TMP_FILE"
                remember_larger_webp "$FILE" "$QUALITY"
            elif mv "$TMP_FILE" "$FILE"; then
                SAVED=$((ORIGINAL_SIZE - NEW_SIZE))
                echo "✅ Success! Final Size: $(bytes_to_human $NEW_SIZE) (Saved $(bytes_to_human $SAVED), q${USED_QUALITY})"
            else
                echo "❌ Error: Could not replace WebP. Original kept."
                rm -f "$TMP_FILE"
            fi
            continue
        fi

        # 小 GIF 不转 WebP。用户要处理的是体积过大的 GIF
        if [ "$EXT" = "gif" ] && [ "$ORIGINAL_SIZE" -lt "$GIF_MIN_SIZE" ]; then
            continue
        fi

        QUALITY=$(still_quality_start "$ORIGINAL_SIZE")
        LEVEL_TAG="q${QUALITY}"

        if [ -f "$WEBP_FILE" ]; then continue; fi

        # 上次已经确认这个画质下 WebP 更大，原图没改过就不再重转
        if skip_record_matches "$FILE" "$QUALITY"; then
            note_repeated_skip
            continue
        fi

        echo "Converting ($LEVEL_TAG): $(basename "$FILE") [$(bytes_to_human $ORIGINAL_SIZE)] ..."

        # GIF 必须走 gif2webp，cwebp 只会留下第一帧
        if [ "$EXT" = "gif" ]; then
            if [ -z "$GIF_TOOL" ]; then
                echo "❌ Error: No GIF converter."
                continue
            fi

            TMP_FILE="${BASENAME}.webp_compressing_tmp.webp"
            rm -f "$TMP_FILE"

            if [ "$GIF_TOOL" == "gif2webp" ]; then
                gif2webp -lossy -q "$QUALITY" -m 4 -mt "$FILE" -o "$TMP_FILE"
                RESULT=$?
            else
                ffmpeg -y -v error -nostdin -i "$FILE" \
                    -c:v libwebp -lossless 0 -q:v "$QUALITY" -compression_level 4 -loop 0 "$TMP_FILE"
                RESULT=$?
            fi

            if [ $RESULT -eq 0 ] && [ -f "$TMP_FILE" ]; then
                NEW_SIZE=$(stat -f%z "$TMP_FILE")

                if [ "$NEW_SIZE" -lt 100 ]; then
                    echo "❌ WebP output is too small. Original kept."
                    rm -f "$TMP_FILE"
                elif [ "$NEW_SIZE" -ge "$ORIGINAL_SIZE" ]; then
                    echo "⏭ WebP is larger ($(bytes_to_human $NEW_SIZE)). Original kept."
                    rm -f "$TMP_FILE"
                    remember_larger_webp "$FILE" "$QUALITY"
                elif mv "$TMP_FILE" "$WEBP_FILE"; then
                    SAVED=$((ORIGINAL_SIZE - NEW_SIZE))
                    TOTAL_SAVED=$((TOTAL_SAVED + SAVED))
                    rm "$FILE"
                    echo "✅ Success! Final Size: $(bytes_to_human $NEW_SIZE) (Saved $(bytes_to_human $SAVED))"
                else
                    echo "❌ Error: Could not replace with WebP. Original kept."
                    rm -f "$TMP_FILE"
                fi
            else
                echo "❌ Error: Conversion failed."
                rm -f "$TMP_FILE"
            fi
            continue
        fi

        # 核心转换逻辑
        # HEIC 先解码成临时 PNG，再交给原来的转换器。临时 PNG 用完就删。
        INPUT_FILE="$FILE"
        DECODE_TMP=""
        if is_heif_image "$FILE"; then
            DECODE_TMP="${FILE%/*}/.${FILE##*/}.heic_decode_tmp.png"
            rm -f "$DECODE_TMP"
            if ! sips -s format png "$FILE" --out "$DECODE_TMP" >/dev/null 2>&1 || [ ! -s "$DECODE_TMP" ]; then
                echo "❌ Error: Conversion failed."
                rm -f "$DECODE_TMP"
                continue
            fi
            INPUT_FILE="$DECODE_TMP"
        fi

        rm -f "$TMP_FILE"
        if ! USED_QUALITY=$(compress_still_to_limit "$INPUT_FILE" "$TMP_FILE" "$ORIGINAL_SIZE"); then
            [ -n "$DECODE_TMP" ] && rm -f "$DECODE_TMP"
            echo "❌ Error: Conversion failed."
            rm -f "$TMP_FILE"
            continue
        fi

        [ -n "$DECODE_TMP" ] && rm -f "$DECODE_TMP"

        NEW_SIZE=$(stat -f%z "$TMP_FILE")
        if [ "$NEW_SIZE" -lt 100 ]; then
            echo "❌ WebP output is too small. Original kept."
            rm -f "$TMP_FILE"
        elif [ "$NEW_SIZE" -ge "$ORIGINAL_SIZE" ]; then
            echo "⏭ WebP is larger ($(bytes_to_human $NEW_SIZE)). Original kept."
            rm -f "$TMP_FILE"
            remember_larger_webp "$FILE" "$QUALITY"
        elif mv "$TMP_FILE" "$WEBP_FILE"; then
            SAVED=$((ORIGINAL_SIZE - NEW_SIZE))
            rm "$FILE"
            echo "✅ Success! Final Size: $(bytes_to_human $NEW_SIZE) (Saved $(bytes_to_human $SAVED), q${USED_QUALITY})"
        else
            echo "❌ Error: Could not replace with WebP. Original kept."
            rm -f "$TMP_FILE"
        fi
    done
done

echo "---"
echo "All finished."
echo "Total estimated space saved: $(bytes_to_human $TOTAL_SAVED)"
if [ -f "$SKIP_REPEAT_FILE" ]; then
    SKIP_REPEAT=$(cat "$SKIP_REPEAT_FILE")
    if [ "$SKIP_REPEAT" -gt 0 ]; then
        echo "Left unchanged: $SKIP_REPEAT image(s) already known to become larger as WebP."
    fi
fi
if [ -f "$ANIM_SKIP_FILE" ]; then
    ANIM_SKIP=$(cat "$ANIM_SKIP_FILE")
    if [ "$ANIM_SKIP" -gt 0 ]; then
        echo "Left unchanged: $ANIM_SKIP animated WebP file(s)."
    fi
fi
rm -f "$COUNT_FILE" "$SKIP_REPEAT_FILE" "$ANIM_SKIP_FILE"
