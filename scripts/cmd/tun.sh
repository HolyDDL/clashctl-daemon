#!/usr/bin/env bash

# shellcheck disable=SC1091  # 独立 source（测试）时补载依赖；经 clashctl.sh 加载时已存在。
declare -F _clashctl_run_in_bash >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../lib/shell.sh"

clashtun() {
    case "${1:-}" in
    -h | --help)
        tun_help
        return 0
        ;;
    esac
    if ! _clashctl_in_bash; then
        _clashctl_run_in_bash clashtun "$@"
        return
    fi
    [ "$#" -le 1 ] || { _ui_error '用法: clashctl tun [on|off]'; return 1; }
    case "${1:-}" in
    on|off)
        (
            trap 'operation_lock_release' EXIT
            trap 'exit 129' HUP
            trap 'exit 130' INT
            trap 'exit 143' TERM
            operation_lock_acquire || exit 1
            "tun$1"
        )
        ;;
    '')
        tunstatus
        ;;
    *) _ui_error '用法: clashctl tun [on|off]'; return 1 ;;
    esac
}

tunoff() {
    if ! tunstatus >/dev/null; then
        # 用户单元会跳过 TUN 配置；helper 已退出时也必须允许清除配置。
        detect_service_manager
        [ "${service_manager:-}" = systemd-user ] && _is_tun_enabled || return 0
    fi
    detect_service_manager
    if [ "${service_manager:-}" = systemd-user ]; then
        # 用户后端会同时停止 unit 与仍存在的 helper；没有 helper 时无需 sudo。
        service_stop >/dev/null || return 1
    else
        service_sudo_stop >/dev/null || return 1
    fi
    service_is_active >&/dev/null || {
        "$BIN_YQ" -i '.tun.enable = false' "$CLASH_CONFIG_MIXIN" || return 1
        _merge_config || return 1
        _kernel_start || return 1
        tunstatus >&/dev/null || _okcat "Tun 模式已关闭"
        return 0
    }
    tunstatus >/dev/null && _failcat "Tun 模式关闭失败"
}

_tun_restore() {
    local backup=$1 previous_state=$2 attempted_start=$3
    local stopped=true
    if [ "$attempted_start" = true ]; then
        service_stop_checked || stopped=false
    fi
    cp -p -- "$backup/mixin" "$CLASH_CONFIG_MIXIN" || return 1
    if [ -f "$backup/runtime" ]; then
        cp -p -- "$backup/runtime" "$CLASH_CONFIG_RUNTIME" || return 1
    else
        command rm -f -- "$CLASH_CONFIG_RUNTIME" || return 1
    fi
    [ "$stopped" = true ] || return 1
    if [ "$previous_state" = running ]; then
        local state
        state=$(service_state) || return 1
        case $state in
        running) ;;
        stopped|failed) _kernel_start && service_is_active || return 1 ;;
        *) return 1 ;;
        esac
    fi
    return 0
}

tunon() (
    tunstatus >/dev/null 2>&1 && return 0
    _tun_check_device_available || return 1
    local previous_state backup restore=false attempted_start=false
    previous_state=$(service_state) || { _ui_error '无法查询切换前的服务状态'; return 1; }
    case $previous_state in
    running|stopped|failed) ;;
    *) _ui_error '请等待服务状态稳定后再开启 TUN'; return 1 ;;
    esac

    backup=$(mktemp -d -- "$CLASH_DATA_DIR/.tun.XXXXXX") || return 1
    trap '
        trap "" HUP INT TERM
        if [ "$restore" = true ] && ! _tun_restore "$backup" "$previous_state" "$attempted_start"; then
            _ui_error "TUN 切换失败，未能完整恢复，配置备份位于 $backup"
            exit 1
        fi
        command rm -rf -- "$backup"
    ' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    cp -p -- "$CLASH_CONFIG_MIXIN" "$backup/mixin" || return 1
    if [ -e "$CLASH_CONFIG_RUNTIME" ]; then
        cp -p -- "$CLASH_CONFIG_RUNTIME" "$backup/runtime" || return 1
    fi
    restore=true
    service_stop_checked || return 1
    "$BIN_YQ" -i '.tun.enable = true' "$CLASH_CONFIG_MIXIN" || return 1
    _merge_config || return 1
    attempted_start=true
    _kernel_start privileged || { _ui_error 'Tun 模式开启失败'; return 1; }
    sleep 1
    if ! tunstatus >/dev/null 2>&1; then
        [ "$CLASHCTL_KERNEL" = mihomo ] || { _ui_error '未检测到活动 TUN 网卡'; return 1; }
        service_stop_checked || return 1
        "$BIN_YQ" -i '.tun.auto-redirect = false' "$CLASH_CONFIG_MIXIN" || return 1
        _merge_config || return 1
        _kernel_start privileged || return 1
        sleep 1
        tunstatus >/dev/null 2>&1 || { _ui_error 'Tun 模式开启失败，请检查代理内核日志'; return 1; }
    fi
    restore=false
    _okcat "Tun 模式已开启"
)

tun_help() {
    cat <<'EOF'
用法: clashctl tun [on|off]

  无参数    查看实际 TUN 状态
  on        通过 sudo 启动特权内核并启用 TUN
  off       关闭 TUN，恢复普通代理内核

普通 HTTP/SOCKS 代理无需 sudo。TUN 会更改系统路由，需要管理员授权。
用户级服务不会在登录时自动启动无权限的 TUN 副本。
EOF
}
