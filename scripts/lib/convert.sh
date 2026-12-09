#!/usr/bin/env bash

# allow_convert=false（raw 策略）时，校验失败即失败，不回退 subconverter。
_download_config() {
    local dest=$1
    local url=$2
    local allow_convert=${3:-true}
    [ "${url:0:4}" = 'file' ] || _ui_emit_fd 1 step '下载订阅'
    _download_raw_config "$dest" "$url" || return 1
    _normalize_sub_config "$dest" || return 1

    _is_native_yaml_config "$dest" && {
        if [ "${CLASHCTL_INSTALL_RUNNING:-}" != 1 ] || [ "${_INSTALL_VERBOSE:-}" = 1 ]; then
            _ui_emit_fd 1 info '检测到原生 Clash/Mihomo 配置'
        fi
        _valid_config "$dest" && _valid_sub_nodes "$dest" && return
        [ "$allow_convert" = true ] || {
            _errorcat "raw 模式下原生配置校验失败（未尝试转换），可改用默认策略或 --convert"
            return 1
        }
        _ui_warn "原生配置验证失败：尝试订阅转换..."
        cp -p -- "$dest" "${dest}.raw" || return 1
        _download_convert_config "$dest" "$url" || return
        _normalize_sub_config "$dest" || return
        _valid_config "$dest" && _valid_sub_nodes "$dest"
        return
    }

    _is_html_response "$dest" && {
        _errorcat "订阅响应疑似 HTML 页面，请检查订阅链接或 User-Agent"
        return 1
    }

    _ui_emit_fd 1 step '验证订阅配置...'
    _valid_config "$dest" && _valid_sub_nodes "$dest" && return

    [ "$allow_convert" = true ] || {
        _errorcat "raw 模式下配置校验失败（未尝试转换），可改用默认策略或 --convert"
        return 1
    }
    _ui_warn "验证失败：尝试订阅转换..."
    cp -p -- "$dest" "${dest}.raw" || return 1
    _download_convert_config "$dest" "$url" || return
    _normalize_sub_config "$dest" || return
    _valid_config "$dest" && _valid_sub_nodes "$dest"
}

_normalize_sub_config() {
    local dest=$1

    [ -s "$dest" ] || {
        _errorcat "订阅响应为空，请检查订阅链接"
        return 1
    }

    LC_ALL=C sed -i '1s/^\xEF\xBB\xBF//' "$dest" 2>/dev/null || true
    sed -i 's/\r$//' "$dest" 2>/dev/null || true

    command -v iconv >/dev/null || return 0
    iconv -f UTF-8 -t UTF-8 "$dest" >/dev/null 2>&1 && return 0

    local charset
    for charset in GB18030 GBK BIG5; do
        iconv -f "$charset" -t UTF-8 "$dest" -o "${dest}.utf8" 2>/dev/null && {
            /bin/mv -f "${dest}.utf8" "$dest"
            _okcat '🔤' "订阅已从 $charset 转为 UTF-8"
            return 0
        }
    done

    /usr/bin/rm -f "${dest}.utf8" 2>/dev/null
    return 0
}

_is_html_response() {
    LC_ALL=C grep -qiE '<[[:space:]]*(!doctype|html|head|body|title)([[:space:]>]|$)' "$1"
}

_is_native_yaml_config() {
    "$BIN_YQ" -e '
      ((.proxies // []) | (type == "!!seq" and length > 0)) or
      ((.proxy-providers // {}) | (type == "!!map" and length > 0))
    ' "$1" >/dev/null 2>&1
}

_valid_sub_nodes() {
    local config=$1 count
    count=$("$BIN_YQ" '
      ((.proxies // []) | length) +
      ((.proxy-providers // {}) | length)
    ' "$config" 2>/dev/null) || return 0

    [ "${count:-0}" -gt 0 ] || {
        _errorcat "订阅未解析出任何节点，请检查订阅内容或转换器版本"
        return 1
    }
}

_download_raw_config() {
    local dest=$1
    local url=$2

    # 抓取响应头以解析机场流量信息（subscription-userinfo）。curl 用 --dump-header；
    # wget 回退路径不抓头（流量信息为尽力而为，绝大多数走 curl）。
    local header hdr_opt=()
    header=$(mktemp "${CLASH_RESOURCES_DIR}/.header.XXXXXX" 2>/dev/null) && hdr_opt=(--dump-header "$header")

    # --connect-timeout 快速判定不可达；--max-time 为单次尝试总时长；
    # --retry + --retry-delay + --retry-connrefused 让海外/抖动订阅真正获得重试机会。
    curl \
        --silent \
        --show-error \
        --fail \
        --location \
        --connect-timeout "${CLASHCTL_SUB_CONNECT_TIMEOUT:-5}" \
        --max-time "${CLASHCTL_SUB_TIMEOUT:-20}" \
        --retry "${CLASHCTL_SUB_RETRY:-2}" \
        --retry-delay 1 \
        --retry-connrefused \
        --user-agent "$CLASHCTL_SUB_UA" \
        "${hdr_opt[@]}" \
        --output "$dest" \
        -- "$url" ||
        wget \
            --no-verbose \
            --connect-timeout "${CLASHCTL_SUB_CONNECT_TIMEOUT:-5}" \
            --timeout "${CLASHCTL_SUB_TIMEOUT:-20}" \
            --tries "$((${CLASHCTL_SUB_RETRY:-2} + 1))" \
            --user-agent "$CLASHCTL_SUB_UA" \
            --output-document "$dest" \
            -- "$url"
    local rc=$?

    [ -n "$header" ] && {
        [ "$rc" -eq 0 ] && {
            # shellcheck disable=SC2034  # 供 sub.sh 读取
            FETCH_USERINFO=$(_header_value "$header" 'subscription-userinfo') || FETCH_USERINFO=''
            # shellcheck disable=SC2034
            FETCH_FILENAME=$(_attachment_filename "$header") || FETCH_FILENAME=''
        }
        /usr/bin/rm -f "$header"
    }
    return "$rc"
}

# 取响应头某字段值（大小写不敏感；重定向时 curl 累积多段头，取最后一段）
_header_value() {
    local header_file=$1 key=$2
    grep -i "^[[:space:]]*${key}:" "$header_file" 2>/dev/null |
        tail -1 | cut -d: -f2- | tr -d '\r' |
        sed -E 's/^[[:space:]]+//;s/[[:space:]]+$//'
}

# 从 content-disposition 提取文件名；优先 RFC 5987 的 filename*=（百分号编码解回 UTF-8）
_attachment_filename() {
    local header_file=$1 disposition filename
    disposition=$(_header_value "$header_file" 'content-disposition')
    [ -z "$disposition" ] && return 0

    filename=$(grep -oE "filename\*=[^;]*" <<<"$disposition" | head -1)
    if [ -n "$filename" ]; then
        filename=${filename#filename\*=}
        filename=${filename#*\'\'} # 去掉 charset''lang 前缀，如 UTF-8''
        filename=$(printf '%b' "${filename//%/\\x}")
    else
        filename=$(grep -oE 'filename="?[^";]*' <<<"$disposition" | head -1)
        filename=${filename#filename=}
        filename=${filename#\"}
    fi
    printf '%s\n' "$filename"
}

# Generate from the already downloaded bytes. The generator reads generate.ini
# next to its -f configuration and needs no listening socket or subscription URL.
_download_convert_config() (
    umask 077
    local dest=$1 url=$2 work item rc=0
    if [ ! -s "$dest" ]; then
        case $url in
        ss://*|ssr://*|vmess://*|vless://*|trojan://*|hysteria://*|hysteria2://*|hy2://*|tuic://*)
            # --convert also accepts a single share link as a subscription.
            printf '%s' "$url" | base64 -w0 >"$dest" || return 1 ;;
        *) _download_raw_config "$dest" "$url" || return 1 ;;
        esac
    fi
    [ -x "$BIN_SUBCONVERTER" ] || _ci_provision subconverter || return 1
    work=$(mktemp -d "${CLASH_RESOURCES_DIR}/.convert.XXXXXX") || return 1
    trap 'command rm -rf -- "$work"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # Share the installed templates and rules. Keep inputs, output, caches and
    # the artifact definition private to this invocation, including on retries.
    for item in "$BIN_SUBCONVERTER_DIR"/*; do
        case ${item##*/} in
        pref.yml|generate.ini|subscription.txt|result.yaml|latest.log|cache) continue ;;
        esac
        ln -s -- "$item" "$work/" || return 1
    done
    cp -- "$BIN_SUBCONVERTER_CONFIG" "$work/pref.yml" || return 1
    cp -- "$dest" "$work/subscription.txt" || return 1
    printf '%s\n' '[clashctl]' 'target=clash' 'url=subscription.txt' 'path=result.yaml' >"$work/generate.ini" || return 1
    # Local files require authorization in subconverter. Generator mode runs
    # in the foreground without publishing an API.
    API_MODE=false timeout -k 2 "${CLASHCTL_SUB_TIMEOUT:-20}" "$BIN_SUBCONVERTER" \
        -g --artifact clashctl -f "$work/pref.yml" >"$work/latest.log" 2>&1 || rc=$?
    command mv -fT -- "$work/latest.log" "$BIN_SUBCONVERTER_LOG" || return 1
    [ "$rc" -eq 0 ] && [ -s "$work/result.yaml" ] || {
        _errorcat "订阅转换失败，请检查日志：$BIN_SUBCONVERTER_LOG"
        return 1
    }
    command mv -fT -- "$work/result.yaml" "$dest"
)
