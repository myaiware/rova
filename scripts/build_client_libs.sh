#!/bin/bash
# Builds libpq and libmysqlclient with OpenSSL from pinned sources for macOS 14 on arm64 into PREFIX,
# so Rova.app can carry them: cmake -DROVA_PQ_PREFIX=PREFIX -DROVA_MYSQL_PREFIX=PREFIX -DROVA_EMBED_CLIENT_LIBS=ON
#
# Usage: scripts/build_client_libs.sh PREFIX [WORK_DIR]
#        scripts/build_client_libs.sh --mysql-source DIR   (download the verified MySQL source, print its path)
# Exit 0 built (or already built), 1 failed, 2 usage.
set -euo pipefail

OPENSSL_VERSION=3.5.10
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
POSTGRES_VERSION=19.0
POSTGRES_SHA256=a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d
MYSQL_VERSION=8.4.13.1
MYSQL_SHA256=e4b78afe83375e672f674662725049e17db17db2fb18060c64933e54e1ec6502

usage() {
    echo "usage: $0 PREFIX [WORK_DIR]" >&2
    echo "       $0 --mysql-source DIR" >&2
    exit 2
}
mysql_source=0
if [ "${1:-}" = --mysql-source ]; then
    [ $# -eq 2 ] || usage
    mysql_source=1
    work=$2
else
    { [ $# -ge 1 ] && [ $# -le 2 ]; } || usage
    mkdir -p "$1"
    prefix=$(cd "$1" && pwd)
    work=${2:-$(mktemp -d "${TMPDIR:-/tmp}/rova_clientlibs.XXXXXX")}
fi
mkdir -p "$work"
work=$(cd "$work" && pwd)

log() { printf '== %s\n' "$*" >&2; }

# Runs a build step quietly and shows the end of its log when it fails.
run() {
    local name=$1
    shift
    if ! "$@" > "$work/$name.log" 2>&1; then
        echo "build_client_libs: $name failed, last lines of $work/$name.log:" >&2
        tail -40 "$work/$name.log" >&2
        if [ -f config.log ]; then
            echo "build_client_libs: last tests in $PWD/config.log:" >&2
            sed -n '/^## Core tests/,/^## Cache variables/p' config.log | tail -30 >&2
        fi
        exit 1
    fi
}

# Usage: fetch FILE SHA256 URL...; tries each URL in turn and leaves the one that served the file in $url.
fetch() {
    local out="$work/$1" sum=$2
    shift 2
    if [ -f "$out" ] && echo "$sum  $out" | shasum -a 256 -c - > /dev/null 2>&1; then
        url=$1
        return
    fi
    for url in "$@"; do
        log "download $url"
        if ! curl -fsSL --retry 3 -o "$out.part" "$url"; then
            continue
        fi
        if echo "$sum  $out.part" | shasum -a 256 -c - > /dev/null 2>&1; then
            mv "$out.part" "$out"
            return
        fi
        echo "build_client_libs: checksum mismatch for $url" >&2
    done
    rm -f "$out.part"
    echo "build_client_libs: no verified download of $(basename "$out")" >&2
    exit 1
}

# MySQL moves a release from Downloads to its archives once the next one is out.
fetch_mysql() {
    fetch "mysql-$MYSQL_VERSION.tar.gz" "$MYSQL_SHA256" \
        "https://cdn.mysql.com/Downloads/MySQL-8.4/mysql-$MYSQL_VERSION.tar.gz" \
        "https://cdn.mysql.com/archives/mysql-8.4/mysql-$MYSQL_VERSION.tar.gz"
}

if [ "$mysql_source" -eq 1 ]; then
    fetch_mysql
    echo "$work/mysql-$MYSQL_VERSION.tar.gz"
    exit 0
fi

export MACOSX_DEPLOYMENT_TARGET=14.0
# autoconf links whatever LIBS names, so a LIBS set by the caller breaks the libpq configure.
unset LIBS
arch_flags="-arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
jobs=$(sysctl -n hw.ncpu)
stamps="$prefix/share/rova-clientlibs"
licenses="$prefix/share/licenses"
mkdir -p "$stamps" "$licenses"

unpack() {
    rm -rf "${work:?}/$2"
    mkdir -p "$work/$2"
    tar -xf "$work/$1" -C "$work/$2" --strip-components 1
}

built() { [ -f "$stamps/$1" ]; }

# The license text and the exact source of each library travel with the app.
notice() {
    local name=$1 version=$2 url=$3 sum=$4 text=$5
    mkdir -p "$licenses/$name"
    cp "$text" "$licenses/$name/"
    printf '%s %s\nSource: %s\nSHA-256: %s\nBuilt unmodified by scripts/build_client_libs.sh in https://github.com/myaiware/rova\n' \
        "$name" "$version" "$url" "$sum" > "$licenses/$name/SOURCE.txt"
}

if ! built "openssl-$OPENSSL_VERSION"; then
    fetch "openssl-$OPENSSL_VERSION.tar.gz" "$OPENSSL_SHA256" \
        "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
    unpack "openssl-$OPENSSL_VERSION.tar.gz" openssl
    log "build OpenSSL $OPENSSL_VERSION"
    # The system CA bundle in /private/etc/ssl becomes the default trust store; no modules, so no build paths at runtime.
    (cd "$work/openssl" &&
        run openssl-configure ./Configure darwin64-arm64-cc enable-ec_nistp_64_gcc_128 shared no-module no-ssl3 \
            no-ssl3-method no-zlib no-tests no-docs no-apps "--prefix=$prefix" --libdir=lib \
            --openssldir=/private/etc/ssl "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" &&
        run openssl-build make -j"$jobs" build_libs &&
        run openssl-install make install_dev)
    notice openssl "$OPENSSL_VERSION" "$url" "$OPENSSL_SHA256" "$work/openssl/LICENSE.txt"
    touch "$stamps/openssl-$OPENSSL_VERSION"
fi

if ! built "postgresql-$POSTGRES_VERSION"; then
    fetch "postgresql-$POSTGRES_VERSION.tar.bz2" "$POSTGRES_SHA256" \
        "https://ftp.postgresql.org/pub/source/v$POSTGRES_VERSION/postgresql-$POSTGRES_VERSION.tar.bz2"
    unpack "postgresql-$POSTGRES_VERSION.tar.bz2" postgresql
    log "build libpq $POSTGRES_VERSION"
    (cd "$work/postgresql" &&
        run postgresql-configure ./configure "--prefix=$prefix" --with-ssl=openssl --without-icu --without-readline \
            --without-zlib --without-gssapi "CFLAGS=-O2 $arch_flags" "CPPFLAGS=-I$prefix/include" \
            "LDFLAGS=-L$prefix/lib $arch_flags" &&
        run postgresql-build make -C src/interfaces/libpq -j"$jobs" &&
        run postgresql-install make -C src/interfaces/libpq install &&
        run postgresql-headers make -C src/include install)
    notice postgresql "$POSTGRES_VERSION" "$url" "$POSTGRES_SHA256" "$work/postgresql/COPYRIGHT"
    touch "$stamps/postgresql-$POSTGRES_VERSION"
fi

if ! built "mysql-$MYSQL_VERSION"; then
    fetch_mysql
    unpack "mysql-$MYSQL_VERSION.tar.gz" mysql
    log "build libmysqlclient $MYSQL_VERSION"
    run mysql-configure cmake -S "$work/mysql" -B "$work/mysql-build" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        "-DCMAKE_INSTALL_PREFIX=$prefix" -DCMAKE_OSX_ARCHITECTURES=arm64 \
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET" \
        -DINSTALL_INCLUDEDIR=include/mysql -DWITHOUT_SERVER=ON -DWITH_UNIT_TESTS=OFF \
        "-DWITH_SSL=$prefix" -DWITH_ZLIB=bundled -DWITH_ZSTD=bundled -DWITH_FIDO=none \
        -DWITH_BOOST=boost -DCOMPILATION_COMMENT=Rova
    run mysql-build cmake --build "$work/mysql-build" --target libmysql mysqlclient
    # Its SharedLibraries install would also put relinked OpenSSL copies over ours, so the library is copied instead.
    cp -P "$work/mysql-build/library_output_directory/"libmysqlclient*.dylib "$prefix/lib/"
    run mysql-install-dev cmake --install "$work/mysql-build" --component Development
    notice mysql "$MYSQL_VERSION" "$url" "$MYSQL_SHA256" "$work/mysql/LICENSE"
    touch "$stamps/mysql-$MYSQL_VERSION"
fi

log "client libraries in $prefix/lib"
for lib in "$prefix"/lib/lib{pq,mysqlclient,ssl,crypto}.*.dylib; do
    [ -L "$lib" ] || basename "$lib"
done
