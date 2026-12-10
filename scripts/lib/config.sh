#!/usr/bin/env bash

_get_bind_addr() {
  local allow_lan bind_addr
  IFS='|' read -r bind_addr allow_lan < <(
    "$BIN_YQ" '[.bind-address // "*", .allow-lan // false] | join("|")' "$CLASH_CONFIG_RUNTIME"
  )

  case $allow_lan in
  true)
    [ "$bind_addr" = "*" ] && bind_addr=$(_get_local_ip)
    ;;
  false)
    bind_addr=127.0.0.1
    ;;
  esac
  printf '%s\n' "$bind_addr"
}

_detect_proxy_port() {
  local values mixed_port http_port socks_port controller port key entry rc busy conflict=false
  local -a entries reserved selected=() updates=()
  _PROXY_PORT_CONFLICT='No'
  # A running kernel owns its listeners; repeated `on` must not reassign them.
  service_is_active >/dev/null 2>&1 && return 0
  values=$("$BIN_YQ" -er 'select(tag == "!!map") |
    [.mixed-port // 0, .port // 0, .socks-port // 0, .external-controller // ""] | @tsv' \
    "$CLASH_CONFIG_RUNTIME") || return 1
  values=${values//$'\t'/$'\x1f'}
  IFS=$'\x1f' read -r mixed_port http_port socks_port controller <<<"$values"
  controller=${controller##*:}
  if [ "$mixed_port" = 0 ] && [ "$http_port" = 0 ] && [ "$socks_port" = 0 ]; then
    mixed_port=37700
    updates+=('mixed-port:37700')
  fi
  entries=("mixed-port:$mixed_port" "port:$http_port" "socks-port:$socks_port")
  reserved=("$mixed_port" "$http_port" "$socks_port" "$controller")
  for entry in "${entries[@]}"; do
    key=${entry%%:*}
    port=${entry#*:}
    [[ $port =~ ^[0-9]+$ ]] && [ "${#port}" -le 5 ] && ((10#$port <= 65535)) || {
      _ui_error "Invalid proxy port: $key"; return 1;
    }
    port=$((10#$port))
    [ "$port" -ne 0 ] || continue
    rc=0
    _is_port_used "$port" || rc=$?
    busy=false
    case $rc in
    0) busy=true ;;
    1) ;;
    *) _ui_error 'Cannot inspect listening ports (ss/netstat failed).'; return 1 ;;
    esac
    for entry in "${selected[@]}"; do [ "$entry" != "$port" ] || busy=true; done
    [ "$port" != "$controller" ] || busy=true
    if [ "$busy" = true ]; then
      local replacement
      replacement=$(_get_random_port "${reserved[@]}" "${selected[@]}") || return 1
      if [ "$conflict" = false ]; then _PROXY_PORT_CONFLICT='Yes'; fi
      _PROXY_PORT_CONFLICT+=" ($key: $port -> $replacement)"
      conflict=true
      updates+=("$key:$replacement")
      port=$replacement
    fi
    selected+=("$port")
  done
  if [ "${#updates[@]}" -gt 0 ]; then
    _save_listener_settings "${updates[@]}" || return 1
  fi
}

# Validate both files before replacing the user's persisted port selection.
_save_listener_settings() (
  local mixin runtime_backup entry key port
  mixin=$(mktemp "${CLASH_CONFIG_MIXIN}.ports.XXXXXX") || return 1
  runtime_backup=$(mktemp "${CLASH_CONFIG_RUNTIME}.ports.XXXXXX") || { command rm -f -- "$mixin"; return 1; }
  trap 'command rm -f -- "$mixin" "$runtime_backup"' EXIT
  cp -- "$CLASH_CONFIG_MIXIN" "$mixin" && cp -- "$CLASH_CONFIG_RUNTIME" "$runtime_backup" || return 1
  for entry in "$@"; do
    key=${entry%%:*}; port=${entry#*:}
    if [ "$key" = external-controller ]; then
      CONTROLLER_ADDR="$port" "$BIN_YQ" -i '.external-controller = strenv(CONTROLLER_ADDR)' "$mixin" || return 1
    else
      "$BIN_YQ" -i ".\"$key\" = $port" "$mixin" || return 1
    fi
  done
  CLASH_CONFIG_MIXIN="$mixin" _merge_config || return 1
  if ! command mv -f -- "$mixin" "$CLASH_CONFIG_MIXIN"; then
    cp -- "$runtime_backup" "$CLASH_CONFIG_RUNTIME" || _ui_error 'Cannot restore the previous runtime configuration.'
    _ui_error 'Cannot save the selected proxy port.'
    return 1
  fi
)

_detect_ext_addr() {
  local ext_addr ext_ip ext_port rc=0
  EXT_IP='' EXT_PORT=''
  ext_addr=$("$BIN_YQ" '.external-controller // ""' "$CLASH_CONFIG_RUNTIME") || return 1
  # An absent controller is valid for proxy-only operation.
  [ -n "$ext_addr" ] || return 0
  ext_ip=${ext_addr%:*}
  ext_port=${ext_addr##*:}
  [[ $ext_addr == *:* && $ext_port =~ ^[0-9]+$ ]] &&
    [ "${#ext_port}" -le 5 ] && ((10#$ext_port <= 65535)) || {
      _ui_error 'Invalid controller address.'; return 1;
    }
  EXT_IP=$ext_ip
  EXT_PORT=$((10#$ext_port))
  [ "$ext_ip" != '0.0.0.0' ] || EXT_IP=$(_get_local_ip)
  service_is_active >/dev/null 2>&1 && return 0
  # Port zero asks the kernel to allocate an ephemeral listener.
  [ "$EXT_PORT" -ne 0 ] || return 0
  _is_port_used "$EXT_PORT" || rc=$?
  case $rc in
  1) return 0 ;;
  0) ;;
  *) _ui_error 'Cannot inspect controller port (ss/netstat failed).'; return 1 ;;
  esac
  local new_port proxy_values mixed_port http_port socks_port
  proxy_values=$("$BIN_YQ" '[.mixed-port // 0, .port // 0, .socks-port // 0] | @tsv' "$CLASH_CONFIG_RUNTIME") || return 1
  IFS=$'\t' read -r mixed_port http_port socks_port <<<"$proxy_values"
  new_port=$(_get_random_port "$mixed_port" "$http_port" "$socks_port") || return 1
  _save_listener_settings "external-controller:$ext_ip:$new_port" || return 1
  _ui_warn "Controller port conflict: ${EXT_PORT} -> $new_port"
  EXT_PORT=$new_port
}

_get_secret() {
  "$BIN_YQ" '.secret // ""' "$CLASH_CONFIG_RUNTIME"
}

_valid_config() {
  local config="$1"
  [[ ! -e "$config" || "$(wc -l <"$config")" -lt 1 ]] && return 1

  local test_log
  # 校验须与服务同工作目录（resources/ 内含随仓库分发的 geodata）：
  # 配置已迁到 data/，若用 -d "$(dirname config)" 内核会在校验期现下载 geodata。
  test_log=$("$BIN_KERNEL" -d "$CLASH_RESOURCES_DIR" -f "$config" -t 2>&1) || {
    printf '%s\n' "$test_log" >&2
    grep -qs "unsupport proxy type" <<<"$test_log" && {
      local prefix="检测到订阅中包含不受支持的代理协议"
      if [ "$CLASHCTL_KERNEL" = "clash" ]; then
        _errorcat "${prefix}, 推荐安装使用 mihomo 内核"
      else
        _errorcat "${prefix}, 请检查并升级内核版本"
      fi
    }
    return 1
  }
}

# 主配置与订阅使用相同的节点结构约束：解析失败也必须拒绝。
_has_proxy_nodes() {
  [ -s "$1" ] && "$BIN_YQ" -e '
      ((.proxies | type) == "!!seq" and (.proxies | length) > 0) or
      ((.proxy-providers | type) == "!!map" and (.proxy-providers | length) > 0)
    ' "$1" >/dev/null 2>&1
}

# 未选择订阅时允许直连启动；已选订阅缺失或损坏仍须报错。
_require_base_config() {
  if [ "$BIN_YQ" = _missing_yq ]; then
    _missing_yq
    return 1
  fi
  if [ ! -s "$CLASH_CONFIG_BASE" ]; then
    local selected=''
    if [ -e "$CLASH_PROFILES_META" ]; then
      selected=$("$BIN_YQ" -e '
        select(type == "!!map") |
        select(.use == null or (.use | type) == "!!str") |
        .use // ""
      ' "$CLASH_PROFILES_META" 2>/dev/null) || {
        _ui_error '订阅记录无效，无法启动内核'
        _ui_detail '配置文件' "$CLASH_PROFILES_META"
        return 1
      }
    fi
    if [ -n "$selected" ]; then
      _ui_error '已选订阅的主配置缺失或为空，无法启动内核'
      _ui_detail '配置文件' "$CLASH_CONFIG_BASE"
      return 1
    fi
    return 0
  fi
  if ! _has_proxy_nodes "$CLASH_CONFIG_BASE"; then
    _ui_error '主配置无效或缺少代理节点，无法启动内核'
    _ui_detail '配置文件' "$CLASH_CONFIG_BASE"
    return 1
  fi
  local validation_log
  if validation_log=$(_valid_config "$CLASH_CONFIG_BASE" 2>&1); then
    return 0
  fi
  _ui_error '主配置校验失败，无法启动内核'
  _ui_detail '配置文件' "$CLASH_CONFIG_BASE"
  [ -z "$validation_log" ] || printf '%s\n' "$validation_log" >&2
  return 1
}

_merge_config() {
  _require_base_config || return 1
  local candidate rc=0
  candidate=$(mktemp "${CLASH_CONFIG_RUNTIME}.XXXXXX") || return 1
  if [ -s "$CLASH_CONFIG_BASE" ]; then
    _build_runtime_config "$CLASH_CONFIG_BASE" >"$candidate" || rc=$?
  else
    # 仅作为合并输入，不写入订阅配置；Mixin 可覆盖默认直连模式。
    _build_runtime_config <(printf 'mode: direct\n') >"$candidate" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    command rm -f -- "$candidate"
    _errorcat '配置合并失败：请检查主配置与 Mixin'
    return 1
  fi
  if ! _valid_config "$candidate"; then
    _errorcat '合并后的运行配置校验失败'
    _report_runtime_list_types "$candidate"
    command rm -f -- "$candidate"
    return 1
  fi
  if ! command mv -f -- "$candidate" "$CLASH_CONFIG_RUNTIME"; then
    command rm -f -- "$candidate"
    return 1
  fi
}

_report_runtime_list_types() {
  # 检查内核实际读到的文件，只输出字段名和类型，避免输出认证值。
  "$BIN_YQ" -r -N '
    explode(.) |
    (select(has("authentication")) | .authentication | tag |
      select(. != "!!seq") | "authentication 为 " + . + "，应为字符串列表"),
    (select(.tun | has("exclude-src-port")) | .tun.exclude-src-port | tag |
      select(. != "!!seq") | "tun.exclude-src-port 为 " + . + "，应为端口号列表")
  ' "$1" >&2 2>/dev/null || true
}

_build_runtime_config() {
  # shellcheck disable=SC2016
  CLASHCTL_KERNEL=${CLASHCTL_KERNEL:-mihomo} "$BIN_YQ" eval-all '
      ########################################
      #              Load Files              #
      ########################################
      select(fileIndex==0) as $config |
      select(fileIndex==1) as $mixin |

      ########################################
      #              Deep Merge              #
      ########################################
      $mixin |= del(._custom) |
      (($config // {}) * $mixin) as $runtime |
      $runtime |

      # 旧 Mixin 的空列表在 flow 映射里可能被 yq 写成空字符串。
      # 被替换字段的键注释也会干扰序列化，只在生成的运行配置中清除。
      with(select(has("authentication") and (.authentication | tag) == "!!null");
        .authentication = [] | (.authentication | key) line_comment = "") |
      with(select((.tun | has("exclude-src-port")) and (.tun.exclude-src-port | tag) == "!!null");
        .tun.exclude-src-port = [] | (.tun.exclude-src-port | key) line_comment = "") |

      ########################################
      #                 Tun                  #
      ########################################
      (((.tun.enable // false) == true)) as $tunOn |
      # 没拿到全局 IPv6 地址时，严格路由会拒绝发往链路本地地址的 DHCPv6 应答。
      with(select($tunOn and .tun.strict-route == true and strenv(CLASHCTL_KERNEL) == "mihomo" and
                  ((.tun.route-exclude-address // []) | any_c(. == "fe80::/10") | not));
        .tun.route-exclude-address += ["fe80::/10"]
      ) |
      # DNS 默认不接管，仅在 Tun 开启且无任何 dns 配置时补
      # 最小骨架，避免 dns-hijack 劫持的查询收到 SERVFAIL。
      (select($tunOn and ((.dns // {}) | keys | length) == 0) | .dns = {
        "enable": true,
        "listen": "0.0.0.0:1053",
        "enhanced-mode": "fake-ip",
        "nameserver": ["114.114.114.114", "8.8.8.8"]
      }) // . |

      ########################################
      #               Rules                  #
      ########################################
      .rules = (
        ($mixin.rules.prepend // []) +
        ($config.rules // []) +
        ($mixin.rules.append // [])
      ) |

      ########################################
      #                Proxies               #
      ########################################
      .proxies = (
        ($mixin.proxies.prepend // []) +
        (
          ($config.proxies // []) as $configList |
          ($mixin.proxies.override // []) as $overrideList |
          $configList | map(
            . as $configItem |
            (
              $overrideList[] | select(.name == $configItem.name)
            ) // $configItem
          )
        ) +
        ($mixin.proxies.append // [])
      ) |

      ########################################
      #             ProxyGroups              #
      ########################################
      .proxy-groups = (
        ($mixin.proxy-groups.prepend // []) +
        (
          ($config.proxy-groups // []) as $configList |
          ($mixin.proxy-groups.override // []) as $overrideList |
          $configList | map(
            . as $configItem |
            (
              $overrideList[] | select(.name == $configItem.name)
            ) // $configItem
          )
        ) +
        ($mixin.proxy-groups.append // [])
      ) |

      ########################################
      #         ProxyGroups Inject           #
      ########################################
      ($mixin.proxy-groups.inject // {}) as $inj |
      .proxy-groups[] |= (
        . as $g |
        ($inj | .[$g.name] // []) as $extra |
        .proxies = (.proxies + $extra | unique)
      )
    ' "$1" "$CLASH_CONFIG_MIXIN"
}
tunstatus() {
  _tun_is_active && {
    printf 'Tun 状态：启用\n'
    return 0
  }
  printf 'Tun 状态：关闭\n' >&2
  return 1
}
_is_tun_enabled() {
  "$BIN_YQ" -e '.tun.enable == true' "$CLASH_CONFIG_RUNTIME" >&/dev/null
}
_merge_config_restart() {
  local was_tun_active=false

  tunstatus >&/dev/null && was_tun_active=true
  # rc=1：合并/校验失败，runtime 保持旧配置。
  _merge_config || return 1

  if [ "${was_tun_active}" = true ]; then
    service_sudo_stop >/dev/null || return 2
    service_is_active >&/dev/null && {
      _errorcat "请先关闭 Tun 模式"
      return 2
    }
  else
    service_stop >&/dev/null || return 2
  fi

  sleep 0.1

  # rc=2：合并成功（runtime 已是新配置）但服务重启失败
  if _is_tun_enabled; then
    _kernel_start privileged || return 2
    sleep 1
    tunstatus >&/dev/null || {
      _errorcat "Tun 模式重启失败，请检查代理内核日志"
      return 2
    }
  else
    _kernel_start || return 2
  fi
}
