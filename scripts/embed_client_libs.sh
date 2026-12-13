#!/bin/bash
# Copies client libraries and every dependency outside /usr/lib and /System into APP/Contents/Frameworks,
# points their references at @loader_path and signs them ad hoc, so the app loads them without Homebrew.
# License folders found in PREFIX/share/licenses next to a library's PREFIX/lib go to APP/Contents/Resources/Licenses.
#
# Usage: scripts/embed_client_libs.sh APP LIBRARY...
# Exit 0 done, 1 failed, 2 usage.
set -euo pipefail

if [ $# -lt 2 ] || [ ! -d "$1/Contents/MacOS" ]; then
    echo "usage: $0 APP LIBRARY..." >&2
    exit 2
fi
app=$1
shift
dest="$app/Contents/Frameworks"
licenses="$app/Contents/Resources/Licenses"
rm -rf "$dest" "$licenses"
mkdir -p "$dest"
for lib in "$@"; do
    found="$(dirname "$lib")/../share/licenses"
    if [ -d "$found" ]; then
        mkdir -p "$licenses"
        cp -R "$found/" "$licenses/"
    fi
done

fail() {
    echo "embed_client_libs: $*" >&2
    exit 1
}

id_name() {
    local id
    id=$(otool -D "$1" | sed -n 2p)
    basename "${id:-$1}"
}

queue=("$@")
done_names=" "
i=0
while [ "$i" -lt "${#queue[@]}" ]; do
    src=${queue[$i]}
    i=$((i + 1))
    [ -f "$src" ] || fail "missing library $src"
    name=$(id_name "$src")
    case "$done_names" in *" $name "*) continue ;; esac
    done_names="$done_names$name "

    out="$dest/$name"
    cp -L "$src" "$out"
    chmod u+w "$out"
    # Unsigned first, so install_name_tool has no signature to warn about.
    codesign --remove-signature "$out" 2> /dev/null || true
    install_name_tool -id "@rpath/$name" "$out"
    own_id=$(otool -D "$src" | sed -n 2p)
    src_dir=$(cd "$(dirname "$src")" && pwd -P)
    while read -r dep _; do
        case "$dep" in
            /usr/lib/* | /System/*) continue ;;
            "$own_id") continue ;;
            @loader_path/*) path="$src_dir/${dep#@loader_path/}" ;;
            @rpath/*) path="$src_dir/${dep#@rpath/}" ;;
            /*) path=$dep ;;
            *) fail "$name references $dep, which cannot be resolved" ;;
        esac
        [ -f "$path" ] || fail "$name needs $dep, not found at $path"
        install_name_tool -change "$dep" "@loader_path/$(id_name "$path")" "$out"
        queue+=("$path")
    done < <(otool -L "$src" | tail -n +2)
    codesign --force --sign - --timestamp=none "$out"
done

names=""
for file in "$dest"/*; do
    names="$names $(basename "$file")"
done
echo "embed_client_libs:$names"
