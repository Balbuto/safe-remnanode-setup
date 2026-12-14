#!/usr/bin/env bash
# Focused regressions for RKN list updates, GeoIP rules, IPv6, and snapshots.
set -Eeuo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export repo
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/lists" "$tmp/state" "$tmp/snapshots" "$tmp/locks"

cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
follow=0
while (($#)); do
    case "$1" in
        -o) shift; out=${1:-} ;;
        -*) [[ "$1" == *L* ]] && follow=1 ;;
    esac
    shift
done
if [[ "${FAKE_CURL_FAIL:-0}" == 1 ]]; then
    printf '503'
    exit 22
fi
if (( ! follow )); then
    printf '302'
    exit 0
fi
[[ -n "$out" && -f "${FAKE_CURL_BODY:-}" ]] || exit 98
cp -- "$FAKE_CURL_BODY" "$out"
printf '200'
SH

cat > "$tmp/bin/ipset" <<'PY'
#!/usr/bin/env python3
import json, os, shlex, sys
path = os.environ["FAKE_IPSET_STATE"]
try:
    with open(path, encoding="utf-8") as fh:
        sets = json.load(fh)
except (OSError, ValueError):
    sets = {}
args = sys.argv[1:]
if args and args[0] == "restore":
    for raw in sys.stdin:
        parts = shlex.split(raw)
        if not parts:
            continue
        if parts[0] == "create":
            sets.setdefault(parts[1], [])
        elif parts[0] == "flush":
            sets[parts[1]] = []
        elif parts[0] == "add":
            sets.setdefault(parts[1], []).append(parts[2])
elif args and args[0] == "create":
    sets.setdefault(args[1], [])
elif args and args[0] == "swap":
    left, right = args[1], args[2]
    sets[left], sets[right] = sets.get(right, []), sets.get(left, [])
elif args and args[0] == "destroy":
    sets.pop(args[-1], None)
elif args and args[0] == "save":
    if os.environ.get("FAKE_IPSET_SAVE_FAIL") == "1":
        raise SystemExit(42)
    print("create RKN_TEST hash:net")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(sets, fh)
PY

cat > "$tmp/bin/rules-save" <<'SH'
#!/usr/bin/env bash
[[ "${FAKE_RULES_SAVE_FAIL:-0}" == 1 ]] && exit 42
printf '*filter\n:INPUT ACCEPT [0:0]\nCOMMIT\n'
SH
chmod +x "$tmp/bin/curl" "$tmp/bin/ipset" "$tmp/bin/rules-save"

cat > "$tmp/tspu.list" <<'EOF'
198.51.100.0/24
198.51.101.0/24
EOF
cat > "$tmp/gov.list" <<'EOF'
add blacklist-v4 198.51.100.0/24
add blacklist-v4 198.51.101.0/24
EOF
python3 - "$tmp/ipsets.json" <<'PY'
import json, sys
json.dump({
    "TSPUIPS": [f"192.0.2.{n}/32" for n in range(1, 11)],
    "GOVIPS": [f"203.0.113.{n}/32" for n in range(1, 11)],
}, open(sys.argv[1], "w", encoding="utf-8"))
PY
printf '10\n' > "$tmp/state/tspu_count.txt"
printf '10\n' > "$tmp/state/gov_count.txt"

export PATH="$tmp/bin:$PATH" T="$tmp" FAKE_IPSET_STATE="$tmp/ipsets.json"
RKN_LIB="$repo/vendor/rkn-watcher/lib/lists.sh" bash -c '
    LIST_CACHE_DIR="$T/lists"; STATE_DIR="$T/state"; UPDATE_LOG="$T/update.log"
    TSPU_URL="https://lists.invalid/tspu.txt"; GOV_URL="https://lists.invalid/gov.txt"
    MIN_SHRINK_PERCENT=50; MAX_GROW_FACTOR=5
    ensure_dirs() { mkdir -p "$LIST_CACHE_DIR" "$STATE_DIR"; }
    log_update() { :; }
    error() { printf "ERROR: %s\n" "$*" >&2; }
    parse_number() { printf "%s\n" "${1//[^0-9]/}"; }
    ensure_ipset_exists() { ipset create "$1" "${2:-hash:net}" family "${4:-inet}" maxelem "${3:-2000000}" -exist; }
    has_ip6tables() { return 1; }
    source "$RKN_LIB"

    export FAKE_CURL_BODY="$T/tspu.list" FAKE_CURL_FAIL=0 RKN_ALLOW_LIST_SHRINK=0
    if update_tspublock_list >/dev/null; then echo "FAIL: TSPU sanity gate accepted shrink" >&2; exit 1; fi
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["TSPUIPS"]) == 10, sets["TSPUIPS"]
PY

    export FAKE_CURL_BODY="$T/gov.list"
    if update_govips_list >/dev/null; then echo "FAIL: GOVIPS sanity gate accepted shrink" >&2; exit 1; fi
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["GOVIPS"]) == 10, sets["GOVIPS"]
PY

    export FAKE_CURL_BODY="$T/tspu.list" RKN_ALLOW_LIST_SHRINK=1
    update_tspublock_list >/dev/null
    [[ -s "$LIST_CACHE_DIR/tspu.raw" ]] || { echo "FAIL: successful TSPU fetch did not publish cache" >&2; exit 1; }
    before=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")
    export FAKE_CURL_FAIL=1
    if update_tspublock_list >/dev/null; then echo "FAIL: failed fetch was accepted" >&2; exit 1; fi
    after=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")
    [[ "$before" == "$after" ]] || { echo "FAIL: failed fetch truncated last-good cache" >&2; exit 1; }
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["TSPUIPS"]) == 2, sets["TSPUIPS"]
PY
' bash

echo 'PASS: list fetch follows redirects, sanity gates run before ipset swap, and failed downloads preserve cache'

PYTHONDONTWRITEBYTECODE=1 python3 - "$repo/vendor/rkn-watcher/geoip_apply.py" <<'PY'
import importlib.util
import tempfile
from pathlib import Path
from unittest import mock
import urllib.request

path = Path(__import__('sys').argv[1])
spec = importlib.util.spec_from_file_location("rkn_geoip_regression", path)
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)

hook, stages, jumps = g.build_hook_rules(False, [], [], [], [], [], [443], "strict")
assert any(jump[:4] == ["-m", "comment", "--comment", "rkn-watcher-strict"]
           and jump[-2:] == ["-j", "RKN_PROTECT"] and len(jump) == 6 for jump in jumps), jumps
protect = dict(stages)[g.PROTECT_CHAIN]
assert protect[-1] == ["-j", "DROP"]
assert any("-p" in rule and rule[rule.index("-p") + 1] == "udp" for rule in protect)

_, deny_stages, _ = g.build_hook_rules(False, [], [53], [], [], [], [443], "geoip_only")
deny_rules = dict(deny_stages)[g.DENY_CHAIN]
assert {rule[rule.index("-p") + 1] for rule in deny_rules if "-p" in rule} == {"tcp", "udp"}

hook, stages, jumps = g.build_hook_rules(True, [], [], [], [22], ["RU"], [443], "geoip_only")
geoip = dict(stages)[g.ACTION_CHAIN]
assert any("-p" in rule and rule[rule.index("-p") + 1] == "udp" for rule in geoip), geoip
assert any("-p" in jump and jump[jump.index("-p") + 1] == "udp" and jump[-1] == g.ACTION_CHAIN
           for jump in jumps), jumps

hook6, stages6, jumps6 = g.build_hook_rules(
    True, ["2001:db8::1"], [], ["2001:db8::2"], [], ["RU"], [443], "strict",
    deny_set=g.DENY_IP_SET6, allow_set=g.ALLOW_IP_SET6, country_set=g.COUNTRY_SET6)
body = g.render_ruleset(hook6, stages6, jumps6, g.MANAGED_CHAINS6)
declared = {line.split()[0][1:] for line in body.splitlines() if line.startswith(":")}
assert {name for name, _ in stages6} <= declared, (declared, stages6)
assert {g.HOOK_CHAIN6, g.DENY_CHAIN, g.ACTION_CHAIN, g.PROTECT_CHAIN} <= declared

class Response:
    def __init__(self, body): self.body = body
    def __enter__(self): return self
    def __exit__(self, *args): return False
    def read(self): return self.body

with tempfile.TemporaryDirectory() as cache:
    g.CACHE_DIR = cache
    calls = []
    def fake_urlopen(url, timeout=30):
        calls.append(str(url))
        return Response(b"192.0.2.0/24\n2001:db8::/32\n")
    with mock.patch.object(urllib.request, "urlopen", side_effect=fake_urlopen):
        assert g.fetch_country_entries("US", version=4) == ["192.0.2.0/24"]
        assert g.fetch_country_entries("US", version=6) == ["2001:db8::/32"]
    assert "/ipblocks/data/aggregated/us-aggregated.zone" in calls[0], calls
    assert "/ipv6/ipaddresses/aggregated/us-aggregated.zone" in calls[1], calls

print("PASS: strict and GeoIP rules cover TCP/UDP; IPv6 stages and country data are generated")
PY

# Snapshot regressions: failed saves never publish a directory or advance LAST.
T="$tmp" bash -c '
    SNAPSHOT_DIR="$T/snapshots"; LOCK_DIR="$T/locks"
    SNAPSHOT_LOCK_FILE="$LOCK_DIR/snapshot.lock"
    DEFAULT_KEEP_SNAPSHOTS=10; SNAPSHOT_MAX_AGE_DAYS=30
    ensure_dirs() { mkdir -p "$SNAPSHOT_DIR" "$LOCK_DIR"; }
    with_lock() { local lock=$1; shift; "$@"; }
    has_ip6tables() { return 1; }
    _netfilter_tool() { printf "%s/bin/rules-save" "$T"; }
    get_setting() { printf "%s" "$2"; }
    log_action() { :; }
    error() { printf "ERROR: %s\n" "$*" >&2; }
    warn() { printf "WARN: %s\n" "$*" >&2; }
    success() { :; }
    info() { :; }
    source "$repo/vendor/rkn-watcher/lib/snapshots.sh"
    stamp=$(snapshot_state)
    [[ -s "$SNAPSHOT_DIR/$stamp/rules.v4" && -f "$SNAPSHOT_DIR/$stamp/sets" ]]
    [[ "$(cat "$SNAPSHOT_DIR/LAST")" == "$stamp" ]]
    export FAKE_IPSET_SAVE_FAIL=1
    if snapshot_state >/dev/null 2>&1; then echo "FAIL: failed ipset save was accepted" >&2; exit 1; fi
    [[ "$(cat "$SNAPSHOT_DIR/LAST")" == "$stamp" ]] || { echo "FAIL: failed snapshot advanced LAST" >&2; exit 1; }
    [[ $(find "$SNAPSHOT_DIR" -mindepth 1 -maxdepth 1 -type d ! -name ".*" | wc -l) == 1 ]] || {
        echo "FAIL: partial snapshot was published" >&2; exit 1;
    }
' 

echo 'PASS: snapshots publish only after successful save and preserve LAST on failure'

# Both normal and emergency uninstall must remove the IPv6 hook, stage chains, and GeoIP sets.
T="$tmp" bash -c '
    RKN_ROOT="$repo/vendor/rkn-watcher"
    source "$RKN_ROOT/lib/config.sh"
    source "$RKN_ROOT/lib/common.sh"
    source "$RKN_ROOT/lib/firewall.sh"
    source "$RKN_ROOT/lib/services.sh"
    TRACE="$T/cleanup.trace"
    has_ip6tables() { return 0; }
    remove_rule_all() { printf "rule %s\\n" "$*" >> "$TRACE"; }
    ipt() { printf "ipt %s\\n" "$*" >> "$TRACE"; }
    ipt6() { printf "ipt6 %s\\n" "$*" >> "$TRACE"; }
    ipset() { printf "ipset %s\\n" "$*" >> "$TRACE"; }
    remove_managed_firewall
    grep -Fxq "rule 6 INPUT -m comment --comment rkn-watcher-geoip-hook -j RKN_GEOIP_HOOK6" "$TRACE"
    grep -Fxq "ipt6 -F RKN_GEOIP_HOOK6" "$TRACE"
    grep -Fxq "ipt6 -F GEOIP_DROP" "$TRACE"
    grep -Fxq "ipset destroy GEOIP_COUNTRIES_ALLOW6" "$TRACE"
' 
mkdir -p "$tmp/fallback-bin"
for cmd in iptables ip6tables ipset systemctl; do
    cat > "$tmp/fallback-bin/$cmd" <<'SH'
#!/usr/bin/env bash
printf '%s %s\\n' "${0##*/}" "$*" >> "$TRACE"
[[ " $* " == *" -C "* ]] && exit 1
exit 0
SH
    chmod +x "$tmp/fallback-bin/$cmd"
done
T="$tmp" PATH="$tmp/fallback-bin:$PATH" bash -c '
    set -Eeuo pipefail
    RKN_ROOT="$repo/vendor/rkn-watcher"
    TRACE="$T/fallback.trace"; export TRACE
    PATH="$T/fallback-bin:$PATH"; export PATH
    IPT_WAIT=5; BIN_PATH=/not-installed/rkn-watcher
    MANAGED_CHAINS=(TSPUBLOCK GOVBLOCK GEOIP_DROP RKN_GEOIP_HOOK RKN_DENY RKN_PROTECT)
    MANAGED_CHAINS_V6=(TSPUBLOCK6 GOVBLOCK6 RKN_GEOIP_HOOK6 GEOIP_DROP RKN_DENY RKN_PROTECT)
    MANAGED_IPSETS=(TSPUIPS GOVIPS GEOIP_ALLOW_IPS GEOIP_DENY_IPS GEOIP_COUNTRIES_ALLOW)
    MANAGED_IPSETS_V6=(TSPUIPS6 GOVIPS6 GEOIP_ALLOW_IPS6 GEOIP_DENY_IPS6 GEOIP_COUNTRIES_ALLOW6)
    info() { :; }; success() { :; }
    rm() { printf "rm %s\\n" "$*" >> "$TRACE"; }
    source <(sed -n "/^remove_rule_all() {/,/^read_manifest_packages() {/p" "$RKN_ROOT/installer.sh" | head -n -1)
    manual_cleanup
    grep -Fq "ip6tables -w 5 -F RKN_GEOIP_HOOK6" "$TRACE"
    grep -Fq "ip6tables -w 5 -F GEOIP_DROP" "$TRACE"
    grep -Fq "ip6tables -w 5 -F RKN_DENY" "$TRACE"
    grep -Fq "ip6tables -w 5 -F RKN_PROTECT" "$TRACE"
    grep -Fq "ipset destroy GEOIP_COUNTRIES_ALLOW6" "$TRACE"
'
grep -Fq 'MANAGED_CHAINS_V6=(TSPUBLOCK6 GOVBLOCK6 RKN_GEOIP_HOOK6 GEOIP_DROP RKN_DENY RKN_PROTECT)' \
    "$repo/vendor/rkn-watcher/installer.sh"
grep -Fq 'MANAGED_IPSETS_V6=(TSPUIPS6 GOVIPS6 GEOIP_ALLOW_IPS6 GEOIP_DENY_IPS6 GEOIP_COUNTRIES_ALLOW6)' \
    "$repo/vendor/rkn-watcher/installer.sh"
echo 'PASS: normal and emergency uninstall clean IPv6 hooks, stage chains, and GeoIP sets'
