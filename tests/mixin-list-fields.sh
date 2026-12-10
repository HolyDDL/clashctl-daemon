#!/usr/bin/env bash
set -euo pipefail
REPO_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
WORK_DIR=$(mktemp -d)
trap 'command rm -rf -- "$WORK_DIR"' EXIT

export CLASHCTL_HOME="$WORK_DIR/install" CLASHCTL_KERNEL=mihomo
. "$REPO_DIR/scripts/lib/common.sh"
. "$REPO_DIR/scripts/lib/config.sh"
BIN_YQ=${TEST_YQ:-$(command -v yq)}
mkdir -p "$CLASH_DATA_DIR" "$CLASH_RESOURCES_DIR"

types_are_valid() {
    local tags
    tags=$("$BIN_YQ" -r '
      [(select(has("authentication")) | .authentication | tag),
       (select(.tun | has("exclude-src-port")) | .tun.exclude-src-port | tag)]
      | map(select(. != "!!seq")) | join(",")
    ' "$1") || return 1
    [ -z "$tags" ]
}

if [ -n "${TEST_MIHOMO:-}" ]; then
    BIN_KERNEL=$TEST_MIHOMO
    cp -- "$REPO_DIR/resources/"{Country.mmdb,geosite.dat} "$CLASH_RESOURCES_DIR/"
else
    # CI reads the serialized file and applies the two relevant Mihomo type checks.
    _valid_config() { types_are_valid "$1"; }
fi

template="$REPO_DIR/resources/mixin.yaml.example"
sed -e 's/^authentication: \[\]/authentication:/' \
    -e 's/^  exclude-src-port: \[\]/  exclude-src-port:/' "$template" >"$WORK_DIR/legacy.yaml"
cat >"$WORK_DIR/flow.yaml" <<'EOF'
{mode: direct, tun: {enable: false}, proxies: [{name: fixture, type: socks5, server: 127.0.0.1, port: 18080}], rules: ["MATCH,DIRECT"]}
EOF
"$BIN_YQ" '... style = ""' "$WORK_DIR/flow.yaml" >"$WORK_DIR/block.yaml"

for style in flow block; do
    cp -- "$WORK_DIR/$style.yaml" "$CLASH_CONFIG_BASE"
    for mixin in "$template" "$WORK_DIR/legacy.yaml"; do
        cp -- "$mixin" "$CLASH_CONFIG_MIXIN"
        _merge_config
        fields=$("$BIN_YQ" -r '
          [.authentication, .tun.exclude-src-port] | map([tag, length] | join(":")) | join(",")
        ' "$CLASH_CONFIG_RUNTIME")
        [ "$fields" = '!!seq:0,!!seq:0' ]
        cmp -- "$mixin" "$CLASH_CONFIG_MIXIN"
    done
done

cp -- "$WORK_DIR/flow.yaml" "$CLASH_CONFIG_BASE"
printf '{}\n' >"$CLASH_CONFIG_MIXIN"
_merge_config
fields=$("$BIN_YQ" -r '[has("authentication"), (.tun | has("exclude-src-port"))] | join(",")' "$CLASH_CONFIG_RUNTIME")
[ "$fields" = 'false,false' ]

printf 'authentication: ["user:fixture"]\ntun: {exclude-src-port: [80, 443]}\n' >"$CLASH_CONFIG_MIXIN"
_merge_config
fields=$("$BIN_YQ" -r '[.authentication[0], .tun.exclude-src-port[]] | join(",")' "$CLASH_CONFIG_RUNTIME")
[ "$fields" = 'user:fixture,80,443' ]
cp -- "$CLASH_CONFIG_RUNTIME" "$WORK_DIR/runtime.before"

printf 'authentication: ""\ntun: {exclude-src-port: 80}\n' >"$CLASH_CONFIG_MIXIN"
if _merge_config >"$WORK_DIR/error" 2>&1; then
    printf 'Invalid list fields were accepted\n' >&2
    exit 1
fi
grep -Fq 'authentication 为 !!str，应为字符串列表' "$WORK_DIR/error"
grep -Fq 'tun.exclude-src-port 为 !!int，应为端口号列表' "$WORK_DIR/error"
cmp -- "$WORK_DIR/runtime.before" "$CLASH_CONFIG_RUNTIME"
