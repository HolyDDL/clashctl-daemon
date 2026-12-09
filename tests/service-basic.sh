#!/usr/bin/env bash
set -euo pipefail
REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
export CLASHCTL_HOME="$WORK_DIR/home" CLASHCTL_SRC="$REPO_DIR" CLASHCTL_KERNEL=mihomo INIT_TYPE=systemd
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/service.sh"
# 所有服务操作都限制在临时目录，不调用宿主 init。
# 模拟系统级服务，避免普通用户运行测试时被自动切换为 nohup。
_is_root() { return 0; }
_service_target() { printf '%s/unit.service\n' "$WORK_DIR"; }
systemctl() {
    case "$*" in
    'show mihomo.service -p FragmentPath') printf 'FragmentPath=\n' ;;
    *) : ;;
    esac
}
service_enable() { touch "$WORK_DIR/enabled"; }
service_disable() { rm -f "$WORK_DIR/enabled"; }
service_is_active() { [ -f "$WORK_DIR/active" ]; }
service_state() { if service_is_active; then echo running; else echo stopped; fi; }
service_stop() { rm -f "$WORK_DIR/active"; }
_service_unregister() { :; }

printf 'foreign unit\n' >"$WORK_DIR/unit.service"
if install_service >/dev/null 2>&1; then fail 'installer took over a foreign service'; fi
[ "$(cat "$WORK_DIR/unit.service")" = 'foreign unit' ] || fail 'foreign service changed'
if uninstall_service >/dev/null 2>&1; then fail 'uninstaller removed a foreign service'; fi
rm "$WORK_DIR/unit.service"
install_service || fail 'service installation failed'
# shellcheck disable=SC2031  # BIN_KERNEL 由上面的 common.sh 在当前 shell 中初始化。
grep -Fq "ExecStart=$BIN_KERNEL" "$WORK_DIR/unit.service" || fail 'service executable path is wrong'
[ ! -f "$WORK_DIR/enabled" ] || fail 'service was enabled before configuration'
service_enable
touch "$WORK_DIR/active"
uninstall_service || fail 'service uninstall failed'
[ ! -e "$WORK_DIR/active" ] || fail 'service was not stopped'
[ ! -e "$WORK_DIR/enabled" ] || fail 'service was not disabled'
[ ! -e "$WORK_DIR/unit.service" ] || fail 'service definition was not removed'
# runit 必须在配置就绪后加入监督目录，sv up 才能找到服务。
(
    service_manager=runit
    detect_service_manager() { :; }
    _require_base_config() { return 1; }
    if service_start >/dev/null 2>&1; then fail 'runit started without main config'; fi
    [ ! -f "$WORK_DIR/enabled" ] || fail 'runit enabled before main config'
    _require_base_config() { return 0; }
    _valid_config() { return 1; }
    if service_start >/dev/null 2>&1; then fail 'runit started without valid runtime'; fi
    [ ! -f "$WORK_DIR/enabled" ] || fail 'runit enabled before runtime validation'
    _valid_config() { return 0; }
    # shellcheck disable=SC2317  # 由 service_start 间接调用
    sv() { [ -f "$WORK_DIR/enabled" ]; }
    service_start || fail 'runit did not register before starting'
)
# root 启动失败直接返回，不能再尝试 sudo 特权启动。
(
    _is_root() { return 0; }
    service_start() { return 7; }
    _require_base_config() { fail 'root start revalidated before sudo fallback'; }
    rc=0
    service_sudo_start || rc=$?
    [ "$rc" = 7 ] || fail 'root start did not preserve failure status'
)
# A broken manager query before or after stop must not confirm termination.
(
    service_state() { return 1; }
    service_stop() { fail 'unknown initial state triggered stop'; }
    if service_stop_checked; then fail 'unreachable manager reported stopped'; fi
)
(
    service_state() { [ -f "$WORK_DIR/active" ] && printf 'running\n'; }
    touch "$WORK_DIR/active"
    if service_stop_checked; then fail 'failed post-stop query reported stopped'; fi
    [ ! -e "$WORK_DIR/active" ] || fail 'stop was not attempted'
)
printf 'service-basic: ok\n'
