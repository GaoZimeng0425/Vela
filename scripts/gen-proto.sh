#!/bin/sh
# vela.remote.v1 的 Swift 代码生成(ADR-0036)。改 proto/ 后重跑,生成的文件提交进仓(RemoteBridgeProto target)。
# Android 端不用它:gradle 的 protobuf 插件构建时直接读仓库根的 proto/ 生成。
# 依赖(brew):protoc、swift-protobuf(装出 protoc-gen-swift)、protoc-gen-grpc-swift(装出 protoc-gen-grpc-swift-2)。
# 生成代码要与 Package.swift 里锁的 swift-protobuf / grpc-swift-protobuf 版本配套:脚本先打印插件版本,换了插件先对一下。
#
# 用法:scripts/gen-proto.sh [输出目录]
#   输出目录默认 Sources/RemoteBridgeProto(相对仓库根);相对路径按调用时的当前目录解析。
#   生成 proto/vela/remote/v1/ 下的全部 .proto,按包路径放:<输出目录>/vela/remote/v1/<名字>.pb.swift 与 <名字>.grpc.swift;
#   没有 service 声明的 .proto(common.proto)不留 .grpc.swift:grpc 插件对没有 service 的文件也会生成一份空文件,
#   生成后按 .proto 源文件里有没有 service 声明,把没有 service 的那份对应的 .grpc.swift 删掉。
#   生成前先删掉那个目录里旧的 *.pb.swift、*.grpc.swift(删掉的 proto 不留生成物)。
set -eu

usage() {
  echo "用法: $0 [输出目录]" >&2
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  -*) echo "不认识的选项: $1" >&2; usage; exit 2 ;;
esac
if [ $# -gt 1 ]; then
  usage
  exit 2
fi

root=$(cd "$(dirname "$0")/.." && pwd)
package_dir="vela/remote/v1"
out=${1:-"$root/Sources/RemoteBridgeProto"}

for tool in protoc protoc-gen-swift protoc-gen-grpc-swift-2; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "找不到 $tool:先 brew install protobuf swift-protobuf protoc-gen-grpc-swift" >&2
    exit 1
  fi
done

swift_plugin=$(command -v protoc-gen-swift)
grpc_plugin=$(command -v protoc-gen-grpc-swift-2)
echo "protoc: $(protoc --version)"
echo "protoc-gen-swift: $("$swift_plugin" --version 2>&1 | head -n 1)"
echo "protoc-gen-grpc-swift-2: $("$grpc_plugin" --version 2>&1 | head -n 1)($(brew list --versions protoc-gen-grpc-swift 2>/dev/null || echo 'brew 版本未知'))"

set -- "$root/proto/$package_dir"/*.proto
if [ ! -e "$1" ]; then
  echo "proto/$package_dir 下没有 .proto" >&2
  exit 1
fi

mkdir -p "$out/$package_dir"
out=$(cd "$out" && pwd)
rm -f "$out/$package_dir"/*.pb.swift "$out/$package_dir"/*.grpc.swift

protoc --proto_path="$root/proto" \
  --plugin=protoc-gen-swift="$swift_plugin" \
  --swift_out="$out" --swift_opt=Visibility=Public \
  --plugin=protoc-gen-grpc-swift-2="$grpc_plugin" \
  --grpc-swift-2_out="$out" --grpc-swift-2_opt=Visibility=Public \
  "$@"

# grpc 插件对没有 service 的文件也会生成一份空的 .grpc.swift;按源文件里有没有 service 声明,把没有的那份删掉
for src in "$root/proto/$package_dir"/*.proto; do
  name=$(basename "$src" .proto)
  if ! grep -q '^[[:space:]]*service[[:space:]]' "$src"; then
    rm -f "$out/$package_dir/$name.grpc.swift"
  fi
done

echo "已生成到 $out/$package_dir"
