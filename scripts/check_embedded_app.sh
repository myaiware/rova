#!/bin/bash
# Checks the client libraries inside a built Rova.app: references only to the system or the bundle, nothing that
# needs a newer macOS than the app, a valid signature, and with ROVA_TEST_PG_CONNINFO or ROVA_TEST_MYSQL_URL set,
# a query that loads the bundled copy.
#
# Usage: scripts/check_embedded_app.sh APP
# Exit 0 pass, 1 fail, 2 usage.
set -uo pipefail

app=${1:-}
if [ -z "$app" ] || [ ! -x "$app/Contents/MacOS/Rova" ]; then
    echo "usage: $0 APP" >&2
    exit 2
fi
bin="$app/Contents/MacOS/Rova"
frameworks="$app/Contents/Frameworks"
status=0

fail() {
    echo "check_embedded_app: $*" >&2
    status=1
}

minos_of() { otool -l "$1" | awk '/LC_BUILD_VERSION/ { found = 1 } found && $1 == "minos" { print $2; exit }'; }

# Exit 0 when dotted version $1 is not newer than $2.
not_newer() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        split(a, x, "."); split(b, y, ".")
        for (i = 1; i <= 3; i++) { if (x[i] + 0 < y[i] + 0) exit 0; if (x[i] + 0 > y[i] + 0) exit 1 }
        exit 0 }'
}

if ! compgen -G "$frameworks/*.dylib" > /dev/null; then
    echo "check_embedded_app: no libraries in $frameworks" >&2
    exit 1
fi
app_min=$(minos_of "$bin")
for file in "$frameworks"/*.dylib; do
    name=$(basename "$file")
    min=$(minos_of "$file")
    if [ -z "$min" ]; then
        fail "$name has no minimum macOS version"
    elif ! not_newer "$min" "$app_min"; then
        fail "$name needs macOS $min, the app runs on $app_min"
    fi
    while read -r dep _; do
        case "$dep" in
            /usr/lib/* | /System/* | @rpath/*) ;;
            @loader_path/*) [ -f "$frameworks/${dep#@loader_path/}" ] || fail "$name needs $dep, which is not in the app" ;;
            *) fail "$name references $dep outside the app" ;;
        esac
    done < <(otool -L "$file" | tail -n +2)
done
codesign --verify --deep --strict "$app" || fail "the app signature does not verify"

out=$(mktemp -d "${TMPDIR:-/tmp}/rova_embedded.XXXXXX")
query() {
    local kind=$1 flag=$2 target=$3 pattern=$4
    if ! DYLD_PRINT_LIBRARIES=1 "$bin" "$flag" "$target" --sql "SELECT 1 AS one" --snapshot "$out/$kind.png" \
        --size 640x240 > "$out/$kind.out" 2> "$out/$kind.err"; then
        fail "$kind query failed: $(grep -v '^dyld' "$out/$kind.err" | tail -3)"
        return
    fi
    grep -q " rows 1$" "$out/$kind.out" || fail "$kind query returned no row: $(cat "$out/$kind.out")"
    grep -q -E "Rova\.app/Contents/(MacOS/\.\./)?Frameworks/$pattern" "$out/$kind.err" ||
        fail "$kind did not load the client library from the app"
    echo "check_embedded_app: $kind loaded $(grep -o -E "[^ ]*Frameworks/$pattern" "$out/$kind.err" | head -1)"
}
if [ -n "${ROVA_TEST_PG_CONNINFO:-}" ]; then
    query postgresql --pg "$ROVA_TEST_PG_CONNINFO" 'libpq[.0-9]*dylib'
fi
if [ -n "${ROVA_TEST_MYSQL_URL:-}" ]; then
    query mysql --mysql "$ROVA_TEST_MYSQL_URL" 'libmysqlclient[.0-9]*dylib'
fi
rm -rf "$out"

if [ "$status" -eq 0 ]; then
    names=""
    for file in "$frameworks"/*; do
        names="$names $(basename "$file")"
    done
    echo "check_embedded_app:$names pass"
fi
exit "$status"
