<p align="center"><img src="docs/icon.png" alt="Rova" width="112"></p>

# rova
A fast, native macOS database client for SQLite, PostgreSQL and MySQL, with a data grid drawn by Metal

![A query tab grouping one million orders by city and month, with the result below the SQL editor](docs/screenshots/overview.png)

One million orders grouped by city and month, with the frame time and memory in the top right corner

| One million rows, half way down | Saved connections |
| --- | --- |
| ![The orders table scrolled past row 523,000 of 1,000,000](docs/screenshots/grid.png) | ![The connection sheet with three saved connections and a PostgreSQL form](docs/screenshots/connections.png) |

<sub>The orders and servers in the screenshots are made up</sub>

## Download

Pick `Rova_<version>_aarch64.dmg` from the [latest release](https://github.com/myaiware/rova/releases/latest), for macOS 14 or later on Apple Silicon

The build is not signed yet: open Rova once, then allow it in System Settings, Privacy & Security

SQLite works out of the box, PostgreSQL and MySQL load their client library from Homebrew:

| Database | Install |
| --- | --- |
| PostgreSQL | `brew install libpq` |
| MySQL | `brew install mysql-client@8.4` |

## Build

Needs the Xcode command line tools, CMake and Ninja

```sh
cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build
open build/Rova.app
```

This build loads PostgreSQL and MySQL support from Homebrew (`brew install libpq mysql-client@8.4`). To carry the client libraries inside the app instead, build them once from pinned sources (a few minutes, plus about 560 MB of downloads) and point CMake at them:

```sh
scripts/build_client_libs.sh "$PWD/build/clientlibs"
cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DROVA_EMBED_CLIENT_LIBS=ON \
  -DROVA_PQ_PREFIX="$PWD/build/clientlibs" -DROVA_MYSQL_PREFIX="$PWD/build/clientlibs"
cmake --build build
```

## License

Rova is released under the [MIT License](LICENSE). A build with the embedded client libraries also carries OpenSSL (Apache License 2.0), libpq (PostgreSQL License) and the MySQL client library (GPL 2.0 with the Universal FOSS Exception), with their license texts and source links in `Rova.app/Contents/Resources/Licenses`
