#!/usr/bin/env bash
# Provision Ubuntu 24.04 Sortie VMs with Zine's exact CI-pinned toolchain and
# Linux profiling/benchmarking tools. Idempotent; never weakens kernel security.
set -euo pipefail

ZIG_VERSION="0.17.1"
BUN_VERSION="1.5.0"
SHELLCHECK_VERSION="0.9.0-1"
SHELLCHECK_SHA512="8bf4b89ec469b9726451f7cb2c20a1b8517916b94145e12ace53f020c6df0e827ff431a4a8f18ea910433e815cc5b73256e4434d5f51fc747ed573053f3bebed"
BINUTILS_VERSION="2.42-4ubuntu2.11"
FLTK_VERSION="1.4.5"
FLTK_SHA512="c793943e2db4968dd3c6c43e788f4971df7ebab96976e4bfb586b6ccae7dcf76f3f8dad6f91de734042d7cf2be8d19f38f71a8d4c388f6a3c59da63b0b0ef92d"

TMP_DIR="$(mktemp -d /tmp/zine-sortie-setup.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

sudo apt-get -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=2 update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git xz-utils unzip \
    time strace valgrind gdb bpftrace \
    linux-tools-common linux-tools-generic \
    gcc-mingw-w64-i686

# Pinned shellcheck (0.9.0-1, matches .github/workflows/ci.yml)
have_shellcheck="$(dpkg-query -W -f='${Version}' shellcheck 2>/dev/null || true)"
if [[ "$have_shellcheck" != "$SHELLCHECK_VERSION" ]]; then
    sc_deb="shellcheck_${SHELLCHECK_VERSION}_amd64.deb"
    (cd "$TMP_DIR" && apt-get -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=2 download "shellcheck=${SHELLCHECK_VERSION}")
    printf '%s  %s\n' "$SHELLCHECK_SHA512" "${TMP_DIR}/${sc_deb}" | sha512sum -c -
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --no-install-recommends "${TMP_DIR}/${sc_deb}"
fi

# Pinned binutils/readelf (2.42-4ubuntu2.11, matches .github/workflows/ci.yml)
have_binutils="$(dpkg-query -W -f='${Version}' binutils 2>/dev/null || true)"
if [[ "$have_binutils" != "$BINUTILS_VERSION" ]]; then
    binutils_pkgs=(
        binutils
        binutils-x86-64-linux-gnu
        libbinutils
        binutils-common
        libctf0
        libctf-nobfd0
        libgprofng0
        libsframe1
    )
    binutils_paths=()
    for pkg in "${binutils_pkgs[@]}"; do
        deb="${pkg}_${BINUTILS_VERSION}_amd64.deb"
        curl -fsSL --connect-timeout 30 --max-time 120 --retry 2 \
            -o "${TMP_DIR}/${deb}" \
            "https://launchpad.net/ubuntu/+archive/primary/+files/${deb}"
        binutils_paths+=("${TMP_DIR}/${deb}")
    done
    printf '%s  %s\n' \
        5d5376fee3dfb14d7c360e96d988cc141f8c291177f90066d22a8858c709e9e7dba3e3805fab1289f764bb4cf5e6403577b72785951302fc8d9d9331573ac31d "${TMP_DIR}/binutils_${BINUTILS_VERSION}_amd64.deb" \
        98939a11495bc0afbbd4955f6c48449ef0efd0a2c85bbc22d8dad73e6552b41c799ab7d621b9836354956fecbf75b17ccec213dcc030e208a5ac2ec2c1a2f7f4 "${TMP_DIR}/binutils-x86-64-linux-gnu_${BINUTILS_VERSION}_amd64.deb" \
        1e1d3f16553bf9eb1aa84975ae24e86b7092a05a01d6050ee8ad41cf74b14af6778c03afcf3d0e68b053690182b012766edc1e7801af8256ef253228df15aa13 "${TMP_DIR}/libbinutils_${BINUTILS_VERSION}_amd64.deb" \
        | sha512sum -c -
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades --no-install-recommends "${binutils_paths[@]}"
fi

# Pinned FLTK 1.4.5 headers for check_cxx (matches .github/workflows/ci.yml)
if [[ ! -f /usr/local/include/FL/fl_config.h ]]; then
    fltk_tar="fltk-${FLTK_VERSION}-source.tar.gz"
    curl -fsSL --connect-timeout 30 --max-time 120 --retry 2 \
        -o "${TMP_DIR}/${fltk_tar}" \
        "https://github.com/fltk/fltk/releases/download/release-${FLTK_VERSION}/${fltk_tar}"
    printf '%s  %s\n' "$FLTK_SHA512" "${TMP_DIR}/${fltk_tar}" | sha512sum -c -
    sudo mkdir -p /usr/local/include
    sudo tar -xzf "${TMP_DIR}/${fltk_tar}" -C /usr/local/include --strip-components=1 "fltk-${FLTK_VERSION}/FL"
    printf '#ifndef _FL_fl_config_h_\n#define _FL_fl_config_h_\n#define FLTK_HAVE_FORMS 1\n#define FLTK_USE_X11 1\n#define FLTK_USE_STD 0\n#endif\n' \
        | sudo tee /usr/local/include/FL/fl_config.h >/dev/null
fi

# Pinned Zig (matches build.zig.zon .minimum_zig_version)
if [[ "$(zig version 2>/dev/null || true)" != "$ZIG_VERSION" ]]; then
    zig_tar="zig-x86_64-linux-${ZIG_VERSION}.tar.xz"
    curl -fsSL --connect-timeout 30 --max-time 180 --retry 2 \
        -o "${TMP_DIR}/${zig_tar}" \
        "https://ziglang.org/download/${ZIG_VERSION}/${zig_tar}"
    sudo rm -rf "/usr/local/zig-${ZIG_VERSION}"
    sudo mkdir -p "/usr/local/zig-${ZIG_VERSION}"
    sudo tar -xJf "${TMP_DIR}/${zig_tar}" -C "/usr/local/zig-${ZIG_VERSION}" --strip-components=1
    sudo ln -sf "/usr/local/zig-${ZIG_VERSION}/zig" /usr/local/bin/zig
fi

# Pinned Bun (matches .bun-version)
if [[ "$(bun --version 2>/dev/null || true)" != "$BUN_VERSION" ]]; then
    curl -fsSL --connect-timeout 30 --max-time 120 --retry 2 \
        -o "${TMP_DIR}/bun-install.sh" https://bun.sh/install
    bash "${TMP_DIR}/bun-install.sh" "bun-v${BUN_VERSION}"
    sudo ln -sf "${HOME}/.bun/bin/bun" /usr/local/bin/bun
    sudo ln -sf "${HOME}/.bun/bin/bunx" /usr/local/bin/bunx
fi

# Wasmtime for WASM CLI tests and benchmarks
if ! command -v wasmtime >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 30 --max-time 120 --retry 2 \
        -o "${TMP_DIR}/wasmtime-install.sh" https://wasmtime.dev/install.sh
    bash "${TMP_DIR}/wasmtime-install.sh"
    sudo ln -sf "${HOME}/.wasmtime/bin/wasmtime" /usr/local/bin/wasmtime
fi

# Expose installed perf binary when kernel version differs from Ubuntu generic package
if ! command -v perf >/dev/null 2>&1; then
    perf_bin="$(find /usr/lib/linux-tools* -name perf -type f 2>/dev/null | head -n 1 || true)"
    if [[ -n "$perf_bin" ]]; then
        sudo ln -sf "$perf_bin" /usr/local/bin/perf
    fi
fi

printf 'sortie-setup ready: zig=%s bun=%s wasmtime=%s shellcheck=%s binutils=%s\n' \
    "$(zig version)" \
    "$(bun --version)" \
    "$(wasmtime --version | awk '{print $2}')" \
    "$(dpkg-query -W -f='${Version}' shellcheck)" \
    "$(dpkg-query -W -f='${Version}' binutils)"
