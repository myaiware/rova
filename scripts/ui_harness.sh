#!/usr/bin/env bash
# Runs the tests/ui/harness.mm scenarios inside Rova.app, each with a fresh connections file and a scratch Keychain service.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
usage: scripts/ui_harness.sh [-b BUILD_DIR] [-s] [SCENARIO ...]

  -b BUILD_DIR  build folder with Rova.app and librova_ui_harness.dylib, default build
  -s            also capture each screenshot with screencapture (needs Screen Recording permission)
  SCENARIO      create, stale, unreadable, badport, removefail, summary, query, quit, browse, table, edit,
                diagram, design; default all of them.
                purge removes what failed runs left under the scratch Keychain service

create needs ROVA_TEST_PG_CONNINFO and ROVA_TEST_MYSQL_URL, stale needs ROVA_TEST_PG_CONNINFO;
without them those scenarios are skipped; quit adds a failed PostgreSQL transaction when it is set,
and browse a schema with its diagram and a designed table on each server whose variable is set.
Rova takes the focus for a few seconds per scenario.
Exit 0 when every scenario that ran passed, 1 otherwise, 2 for a usage error.
EOF
    exit 2
}

root=$(cd "$(dirname "$0")/.." && pwd)
build=$root/build
capture=0
while getopts "b:sh" opt; do
    case $opt in
        b) build=$OPTARG ;;
        s) capture=1 ;;
        *) usage ;;
    esac
done
shift $((OPTIND - 1))
if [ $# -eq 0 ]; then
    set -- create stale unreadable badport removefail summary query quit browse table edit diagram design
fi
for scenario in "$@"; do
    case $scenario in
        create | stale | unreadable | badport | removefail | summary | query | quit | browse | table | edit | diagram | design | purge) ;;
        *)
            echo "unknown scenario: $scenario" >&2
            usage
            ;;
    esac
done

app=$build/Rova.app/Contents/MacOS/Rova
harness=$build/librova_ui_harness.dylib
if [ ! -x "$app" ] || [ ! -f "$harness" ]; then
    echo "missing $app or $harness, build first: cmake --build $build" >&2
    exit 2
fi
app=$(cd "$(dirname "$app")" && pwd)/Rova
harness=$(cd "$(dirname "$harness")" && pwd)/librova_ui_harness.dylib

service=dev.rova.Rova.uitest
deadline=180
tmp=${TMPDIR:-/tmp}
logs=$(mktemp -d "${tmp%/}/rova_ui.XXXXXX")
echo "logs: $logs"
sqlite3 "$logs/tables.db" "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, city TEXT);
INSERT INTO people VALUES (1, 'Lan', 'Hà Nội'), (2, 'Minh', 'Đà Nẵng'), (3, 'Chi', 'Huế');
CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT);"
: > "$logs/empty.db"

# Starts Rova with the harness, answers its screenshot requests, and stops only that process when it hangs.
launch() {
    local dir=$1 scenario=$2 store=$3
    mkdir -p "$dir"
    ROVA_UI_DIR=$dir ROVA_UI_SCENARIO=$scenario ROVA_UI_CAPTURE=$capture \
        ROVA_UI_SQLITE=$logs/tables.db ROVA_UI_EMPTY_SQLITE=$logs/empty.db \
        ROVA_CONNECTIONS_FILE=$store ROVA_KEYCHAIN_SERVICE=$service MYSQL_UNIX_PORT=/nonexistent/rova-ui.sock \
        DYLD_INSERT_LIBRARIES=$harness "$app" > "$dir/run.out" 2>&1 &
    local pid=$! start=$SECONDS stopped=0 name wid
    while kill -0 "$pid" 2>/dev/null; do
        if [ -f "$dir/shot.req" ]; then
            read -r name wid < "$dir/shot.req"
            rm -f "$dir/shot.req"
            screencapture -x -o -l "$wid" "$dir/$name.png" 2>> "$dir/shots.err" || true
            touch "$dir/shot.ack"
        fi
        if ((stopped == 0)) && ((SECONDS - start > 15)) && ! grep -q '^H ' "$dir/run.out"; then
            echo "the harness did not load into Rova" >> "$dir/run.out"
            kill "$pid" 2>/dev/null || true
            stopped=$SECONDS
        elif ((stopped == 0)) && ((SECONDS - start > deadline)); then
            echo "stopped after ${deadline}s, a Keychain prompt may be waiting" >> "$dir/run.out"
            kill "$pid" 2>/dev/null || true
            stopped=$SECONDS
        elif ((stopped > 0)) && ((SECONDS - stopped > 5)); then
            kill -9 "$pid" 2>/dev/null || true
        fi
        sleep 0.05
    done
    local code=0
    wait "$pid" || code=$?
    return "$code"
}

count() {
    local n
    n=$(grep -c "^H $1" "$2" 2>/dev/null) || true
    echo "${n:-0}"
}

failed=0
for scenario in "$@"; do
    need=
    case $scenario in
        create) need="ROVA_TEST_PG_CONNINFO ROVA_TEST_MYSQL_URL" ;;
        stale) need="ROVA_TEST_PG_CONNINFO" ;;
    esac
    missing=
    for var in $need; do
        if [ -z "${!var:-}" ]; then
            missing="$missing $var"
        fi
    done
    if [ -n "$missing" ]; then
        printf '%-11s skipped, set%s\n' "$scenario" "$missing"
        continue
    fi

    dir=$logs/$scenario
    mkdir -p "$dir/store"
    chmod 700 "$dir/store"
    store=$dir/store/Connections.plist
    if [ "$scenario" = unreadable ]; then
        echo "not a property list" > "$store"
        chmod 000 "$store"
    fi
    code=0
    launch "$dir" "$scenario" "$store" || code=$?
    chmod 700 "$dir/store"

    log=$dir/run.out
    printf '%-11s %s, %s passed, %s failed, %s skipped (exit %s)\n' "$scenario" \
        "$([ "$code" -eq 0 ] && echo pass || echo FAIL)" \
        "$(count PASS "$log")" "$(count FAIL "$log")" "$(count SKIP "$log")" "$code"
    if [ "$code" -ne 0 ]; then
        failed=$((failed + 1))
        grep -E '^H (FAIL|TIMEOUT|refusing)|did not load|stopped after' "$log" | sed 's/^/    /' || true
        left=$(plutil -extract connections raw -o - "$store" 2>/dev/null || echo 0)
        if [ "${left:-0}" -gt 0 ] 2>/dev/null; then
            cleanup_code=0
            launch "$dir/cleanup" cleanup "$store" || cleanup_code=$?
            echo "    cleanup of $left saved connections: exit $cleanup_code"
        fi
    fi
done

if security find-generic-password -s "$service" > /dev/null 2>&1; then
    failed=$((failed + 1))
    echo "Keychain items were left under $service:"
    mkdir -p "$logs/purge/store"
    launch "$logs/purge" purge "$logs/purge/store/Connections.plist" || true
    grep '^H leftover' "$logs/purge/run.out" | sed 's/^H /    /' || true
    if security find-generic-password -s "$service" > /dev/null 2>&1; then
        echo "    some remain, remove them with: security delete-generic-password -s $service"
    fi
fi
echo "logs: $logs"
if [ "$failed" -gt 0 ]; then
    exit 1
fi
