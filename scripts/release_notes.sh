#!/bin/bash
# Prints the release notes of a vMAJOR.MINOR.PATCH tag: the summary in docs/releases/VERSION.md when there is one,
# the commits since the previous v* tag grouped by type, the disk image with its SHA-256, the client libraries the
# app carries and the compare link. A tag that does not exist yet previews the notes for HEAD.
#
# Usage: scripts/release_notes.sh TAG [DMG]
# Exit 0 printed, 1 failed, 2 usage.
set -euo pipefail

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    echo "usage: $0 TAG [DMG]" >&2
    exit 2
fi
tag=$1
dmg=${2:-}
if [[ ! $tag =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    echo "release_notes: $tag is not a vMAJOR.MINOR.PATCH tag" >&2
    exit 2
fi
version=${BASH_REMATCH[1]}

sha=
if [ -n "$dmg" ]; then
    if [ ! -f "$dmg" ]; then
        echo "release_notes: no disk image at $dmg" >&2
        exit 1
    fi
    sha=$(shasum -a 256 "$dmg" | cut -d ' ' -f 1)
fi

cd "$(dirname "$0")/.."

if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
    echo "release_notes: a shallow clone lacks the previous tag, fetch the whole history first" >&2
    exit 1
fi

repo=${GITHUB_REPOSITORY:-$(git remote get-url origin | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')}
url=${GITHUB_SERVER_URL:-https://github.com}/$repo

ref=$tag
if ! git rev-parse -q --verify "refs/tags/$tag" > /dev/null; then
    ref=HEAD
fi
# Empty for the first release, which then lists the whole history.
previous=$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$ref^" 2> /dev/null || true)
if [ "$ref" = HEAD ]; then
    echo "release_notes: $tag does not exist yet, so these are the notes for HEAD since ${previous:-the first commit}" >&2
fi

# A file as the tag has it; a preview reads the working tree, so a summary being written shows too.
at_ref() {
    if [ "$ref" = HEAD ]; then
        cat "$1" 2> /dev/null || true
    else
        git show "$ref:$1" 2> /dev/null || true
    fi
}
pins=$(at_ref scripts/build_client_libs.sh)
pin() { sed -n "s/^$1=//p" <<< "$pins"; }
openssl=$(pin OPENSSL_VERSION)
libpq=$(pin POSTGRES_VERSION)
mysql=$(pin MYSQL_VERSION)
cmake=$(at_ref CMakeLists.txt)
macos=$(sed -n 's/^set(CMAKE_OSX_DEPLOYMENT_TARGET \([0-9.]*\) .*/\1/p' <<< "$cmake")
project=$(sed -n 's/^project(Rova VERSION \([0-9.]*\) .*/\1/p' <<< "$cmake")
if [ -z "$macos" ] || [ -z "$project" ]; then
    echo "release_notes: CMakeLists.txt at $ref has no project version or deployment target" >&2
    exit 1
fi
if [ "$project" != "$version" ]; then
    echo "release_notes: CMakeLists.txt at $ref says $project, not $version" >&2
fi

# feat and fix lose their prefix under a heading of their own; the release commit itself is left out.
changes=$(git log --reverse --no-merges --format='%s' "${previous:+$previous..}$ref" | awk '
    /^chore(\([^)]*\))?: release [0-9]/ { next }
    {
        type = ""
        text = $0
        if (match($0, /^[a-z]+(\([^)]*\))?!?: /)) {
            type = substr($0, 1, RLENGTH)
            text = substr($0, RLENGTH + 1)
            sub(/(\([^)]*\))?!?: $/, "", type)
        }
        line = "* " toupper(substr(text, 1, 1)) substr(text, 2) "\n"
        if (type == "feat") features = features line
        else if (type == "fix") fixes = fixes line
        else if (type == "perf") speed = speed line
        else other = other "* " $0 "\n"
    }
    END {
        if (features) printf "### Features\n\n%s\n", features
        if (fixes) printf "### Fixes\n\n%s\n", fixes
        if (speed) printf "### Performance\n\n%s\n", speed
        if (other) printf "### Other changes\n\n%s\n", other
    }')

image=Rova_${version}_aarch64.dmg
summary=$(at_ref "docs/releases/$version.md")

if [ -n "$summary" ]; then
    printf '%s\n\n' "$summary"
fi
cat << EOF
## Changes

${changes:-No changes since $previous}

## Download

[$image]($url/releases/download/$tag/$image) for Macs with Apple silicon and macOS $macos or newer
EOF
if [ -n "$sha" ]; then
    echo
    echo "SHA-256: \`$sha\`"
fi
echo
echo "Rova is signed ad hoc, not notarized: open it once, then allow it in System Settings, Privacy & Security"
# Releases before the libraries were built from source needed them from Homebrew.
if [ -n "$libpq" ] && [ -n "$mysql" ] && [ -n "$openssl" ]; then
    cat << EOF

## Client libraries

PostgreSQL and MySQL need nothing from Homebrew: the app carries libpq $libpq, libmysqlclient $mysql and OpenSSL $openssl, built from source for macOS $macos

The MySQL client library is GPL 2.0 with the Universal FOSS Exception, so its exact source, \`mysql-$mysql.tar.gz\`, is attached to this release
EOF
fi
echo
if [ -n "$previous" ]; then
    echo "**Full Changelog**: $url/compare/$previous...$tag"
else
    echo "**Full Changelog**: $url/commits/$tag"
fi
