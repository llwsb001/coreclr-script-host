#!/usr/bin/env bash
set -euo pipefail

example_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64) rid=linux-x64 ;;
  Linux/aarch64) rid=linux-arm64 ;;
  Darwin/x86_64) rid=osx-x64 ;;
  Darwin/arm64) rid=osx-arm64 ;;
  *)
    printf '%s\n' '此示例支持 Linux 和 macOS 的 x64、ARM64。' >&2
    exit 1
    ;;
esac

publish_dir="${1:-"$example_dir/bin/demo/$rid"}"
mkdir -p "$publish_dir"
publish_dir=$(cd "$publish_dir" && pwd)
dotnet publish "$example_dir/ScriptPlugin.csproj" -c Release -r "$rid" -o "$publish_dir"

dynamic_args=("$example_dir/host.c" -o "$publish_dir/dynamic-host")
case "$rid" in
  linux-*)
    library=ScriptPlugin.so
    link_args=(-L"$publish_dir" "-l:$library" '-Wl,-rpath,$ORIGIN')
    dynamic_args+=(-ldl)
    ;;
  osx-*)
    library=ScriptPlugin.dylib
    link_args=("$publish_dir/$library" '-Wl,-rpath,@loader_path')
    ;;
esac

"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -DLINKED_HOST "$example_dir/host.c" "${link_args[@]}" -o "$publish_dir/linked-host"
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror "${dynamic_args[@]}"
"$publish_dir/linked-host"
"$publish_dir/dynamic-host" "$publish_dir/$library"
