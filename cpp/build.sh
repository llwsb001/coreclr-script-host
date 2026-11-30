#!/usr/bin/env bash
set -euo pipefail

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="${1:-$src/bin/script-host}"
dotnet_root="${DOTNET_ROOT:-}"
if [[ -z "$dotnet_root" ]]; then
    dotnet_bin="$(command -v dotnet)" || { printf '%s\n' '请安装 .NET 10 SDK 或设置 DOTNET_ROOT' >&2; exit 1; }
    dotnet_bin="$(realpath "$dotnet_bin")"
    dotnet_root="$(dirname "$dotnet_bin")"
fi

case "$(uname -s)" in
    Darwin) platform=osx ;;
    Linux) platform=linux ;;
    *) echo "C++ 对照支持 Linux 和 macOS" >&2; exit 1 ;;
esac
case "$(uname -m)" in
    arm64|aarch64) arch=arm64 ;;
    x86_64) arch=x64 ;;
    *) echo "C++ 对照需要 ARM64 或 x64" >&2; exit 1 ;;
esac
rid="$platform-$arch"

shopt -s nullglob
for candidate in "$dotnet_root/packs/Microsoft.NETCore.App.Host.$rid"/10.*/runtimes/"$rid"/native; do
    if [[ -f "$candidate/libnethost.a" ]]; then
        mkdir -p "$(dirname "$out")"
        "${CXX:-c++}" -std=c++17 -O3 -Wall -Wextra -Werror -I"$candidate" \
            "$src/main.cpp" "$candidate/libnethost.a" -ldl -o "$out"
        exit 0
    fi
done
echo "找不到 $dotnet_root 下的 .NET 10 $rid 宿主开发包" >&2
exit 1
