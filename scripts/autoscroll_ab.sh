#!/usr/bin/env bash
# Interleaved --autoscroll runs. The first run of a batch is the worst, so one warmup per arm is discarded,
# and pairs alternate AB, BA so neither arm always runs first.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: scripts/autoscroll_ab.sh [-n RUNS] [-s SECONDS] [-c COOLDOWN] "A_CMD" ["B_CMD"]

  A_CMD, B_CMD  a Rova binary plus extra flags in one quoted word, for example
                "build/Rova.app/Contents/MacOS/Rova --drawables 3" (no spaces inside paths)
  -n RUNS       measured runs per arm, default 6
  -s SECONDS    autoscroll duration, default 6
  -c COOLDOWN   pause between runs in seconds, default 2

With one command it measures RUNS runs. With two it measures RUNS pairs in alternating order
and compares steady missed refreshes per pair with a sign test.
EOF
    exit 2
}

runs=6
seconds=6
cooldown=2
while getopts "n:s:c:h" opt; do
    case $opt in
        n) runs=$OPTARG ;;
        s) seconds=$OPTARG ;;
        c) cooldown=$OPTARG ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    usage
fi
cmd_a=$1
cmd_b=${2:-}

logs=$(mktemp -d "${TMPDIR:-/tmp}/rova_autoscroll.XXXXXX")
table=$logs/runs.tsv
: > "$table"
echo "logs: $logs"

run_one() {
    local label=$1 arm=$2 pair=$3 cmd=$4
    local log=$logs/$label.log
    local -a argv
    read -r -a argv <<< "$cmd"
    "${argv[@]}" --autoscroll "$seconds" > "$log" 2>&1 &
    local pid=$!
    local deadline=$((SECONDS + ${seconds%.*} + 30))
    while kill -0 "$pid" 2>/dev/null && ((SECONDS < deadline)); do
        sleep 0.5
    done
    kill "$pid" 2>/dev/null || true
    local code=0
    wait "$pid" || code=$?

    local summary idle
    summary=$(grep -m1 '^autoscroll-summary ' "$log" || true)
    idle=$(awk '/^footprint-idle-mb /{print $2; exit}' "$log")
    if [ -z "$summary" ]; then
        summary="autoscroll-summary valid=0 pass=0"
        echo "$label: no summary line (exit $code), see $log" >&2
    fi
    printf '%s\t%s\t%s\t%s\tidle=%s\n' "$label" "$arm" "$pair" "${summary#autoscroll-summary }" "${idle:-0}" >> "$table"
    printf '  %-9s exit %s, %s\n' "$label" "$code" "$(grep -m1 '^result ' "$log" || echo 'no result line')"
    sleep "$cooldown"
}

echo "warmup (discarded)"
run_one warmup_a - - "$cmd_a"
if [ -n "$cmd_b" ]; then
    run_one warmup_b - - "$cmd_b"
fi
: > "$table"

for ((i = 1; i <= runs; i++)); do
    if [ -z "$cmd_b" ]; then
        run_one "a_$i" A "$i" "$cmd_a"
    elif ((i % 2 == 1)); then
        run_one "a_$i" A "$i" "$cmd_a"
        run_one "b_$i" B "$i" "$cmd_b"
    else
        run_one "b_$i" B "$i" "$cmd_b"
        run_one "a_$i" A "$i" "$cmd_a"
    fi
done

awk -F'\t' '
function get(rec, key,   n, parts, i, kv) {
    n = split(rec, parts, " ")
    for (i = 1; i <= n; i++) {
        split(parts[i], kv, "=")
        if (kv[1] == key) return kv[2]
    }
    return ""
}
function median(arr, n,   i, j, t, s) {
    for (i = 1; i <= n; i++) s[i] = arr[i] + 0
    for (i = 2; i <= n; i++) { t = s[i]; for (j = i - 1; j >= 1 && s[j] > t; j--) s[j + 1] = s[j]; s[j + 1] = t }
    if (n == 0) return "-"
    return (n % 2) ? s[(n + 1) / 2] : (s[n / 2] + s[n / 2 + 1]) / 2
}
function binom(n, k,   r, i) { r = 1; for (i = 1; i <= k; i++) r = r * (n - k + i) / i; return r }
function sign_p(w, l,   n, k, p, i) {
    n = w + l
    if (n == 0) return 1
    k = w < l ? w : l
    for (i = 0; i <= k; i++) p += binom(n, i)
    p = 2 * p / (2 ^ n)
    return p > 1 ? 1 : p
}
{
    rec = $4 " " $5
    valid = get(rec, "valid")
    printf "%-6s %-2s valid=%s pass=%s steady_missed=%s startup_missed=%s not_presented=%s longest_gap_ms=%s scroll_mb=%s idle_mb=%s\n",
        $1, $2, valid, get(rec, "pass"), get(rec, "steady_missed"), get(rec, "startup_missed"),
        get(rec, "startup_not_presented") + get(rec, "steady_not_presented"), get(rec, "longest_gap_ms"),
        get(rec, "footprint_scrolling_mb"), get(rec, "idle")
    if (valid != 1) { invalid[$2]++; next }
    k = ++count[$2]
    steady[$2, k] = get(rec, "steady_missed")
    startup[$2, k] = get(rec, "startup_missed")
    notp[$2, k] = get(rec, "startup_not_presented") + get(rec, "steady_not_presented")
    scroll[$2, k] = get(rec, "footprint_scrolling_mb")
    idle[$2, k] = get(rec, "idle")
    by_pair[$2, $3] = steady[$2, k]
    has[$2, $3] = 1
    pairs[$3] = 1
}
END {
    print ""
    for (arm = 0; arm < 2; arm++) {
        a = arm ? "B" : "A"
        n = count[a] + 0
        if (n == 0 && invalid[a] == 0) continue
        delete s1; delete s2; delete s3; delete s4; delete s5
        for (i = 1; i <= n; i++) { s1[i] = steady[a, i]; s2[i] = startup[a, i]; s3[i] = notp[a, i]; s4[i] = scroll[a, i]; s5[i] = idle[a, i] }
        printf "%s median of %d valid runs (%d invalid excluded): steady_missed %s, startup_missed %s, not_presented %s, scroll_mb %s, idle_mb %s\n",
            a, n, invalid[a] + 0, median(s1, n), median(s2, n), median(s3, n), median(s4, n), median(s5, n)
    }
    if (count["B"] + invalid["B"] == 0) exit
    for (p in pairs) {
        if (!(has["A", p] && has["B", p])) { skipped++; continue }
        d = by_pair["B", p] - by_pair["A", p]
        if (d < 0) lower++; else if (d > 0) higher++; else ties++
    }
    printf "pairs: B lower in %d, higher in %d, tied in %d, %d pairs skipped for an invalid run; sign test p = %.3f\n",
        lower, higher, ties, skipped, sign_p(lower + 0, higher + 0)
}' "$table"
