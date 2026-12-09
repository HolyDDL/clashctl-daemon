#!/usr/bin/env bash
# Exercise the real YAML store and lock, with a deterministic download fixture.
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export CLASHCTL_HOME="$work" CLASHCTL_KERNEL=mihomo
. "$repo/scripts/lib/common.sh"
. "$repo/scripts/cmd/sub.sh"
mkdir -p "$CLASH_DATA_DIR" "$CLASH_RESOURCES_DIR"
cp "$repo/resources/profiles.yaml" "$CLASH_PROFILES_META"
_sub_download() {
    _SUB_DL_FILE=$(mktemp "$CLASH_RESOURCES_DIR/.fetch.XXXXXX")
    printf '%s\n' "$payload" >"$_SUB_DL_FILE"
    FETCH_USERINFO='' FETCH_FILENAME=''
}
url=https://fixture.invalid/feed
payload=first
# Even root cannot create a profile under a regular file.
touch "$CLASH_PROFILES_DIR"
if clashsub add --name demo "$url"; then exit 1; fi
! _sub_has demo || exit 1
rm "$CLASH_PROFILES_DIR"
clashsub add --name demo "$url"
profile=$(_sub_get demo path)
generation=$(_sub_get demo generation)
[ -n "$generation" ] && [ "$(cat "$profile")" = first ]
# A completed download may arrive after deletion/re-add, even with the same URL.
clashsub del demo
payload=second
clashsub add --name demo "$url"
printf 'obsolete\n' >"$work/download"
if _with_profiles_lock _sub_update_locked demo "$url" "$profile" "$work/download" '' "$generation"; then exit 1; fi
[ "$(cat "$profile")" = second ]
# Older records without a generation continue to update.
"$BIN_YQ" -i 'del(.profiles[].generation) | .profiles[0].userinfo = "retain"' "$CLASH_PROFILES_META"
payload=third
clashsub update demo
[ "$(cat "$profile")" = third ] && [ "$(_sub_get demo userinfo)" = retain ]

# Fail only the metadata rename after the new profile has already been published.
mv_path=$(command -v mv)
mkdir "$work/bin"
cat >"$work/bin/mv" <<'STUB'
#!/usr/bin/env bash
[ "${!#}" != "$FAIL_META" ] || exit 1
exec "$REAL_MV" "$@"
STUB
chmod +x "$work/bin/mv"
export PATH="$work/bin:$PATH" REAL_MV="$mv_path" FAIL_META="$CLASH_PROFILES_META"
cp "$CLASH_PROFILES_META" "$work/before"
payload=fourth
if clashsub update demo; then exit 1; fi
if clashsub add --name another https://fixture.invalid/other; then exit 1; fi
cmp "$work/before" "$CLASH_PROFILES_META"
[ "$(cat "$profile")" = third ]
[ ! -e "$CLASH_PROFILES_DIR/another.yaml" ]
[ -z "$(find "$CLASH_DATA_DIR" -name '.commit.*' -o -name '*.new.*')" ]
