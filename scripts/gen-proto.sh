#!/bin/zsh
# vela.remote.v1 的 Swift 代码生成(ADR-0036)。改 proto/ 后重跑,生成的文件提交进仓(RemoteBridgeProto target)。
# Android 端不用它:gradle 的 protobuf 插件构建时直接读仓库根的 proto/ 生成。
# 依赖(brew):protoc、swift-protobuf(装出 protoc-gen-swift)、protoc-gen-grpc-swift(装出 protoc-gen-grpc-swift-2)。
# 生成代码要与 Package.swift 里锁的 swift-protobuf / grpc-swift-protobuf 版本配套,换了插件版本先对一下。
#
# 用法:scripts/gen-proto.sh [输出目录]
#   输出目录默认 Sources/RemoteBridgeProto(相对仓库根);相对路径按调用时的当前目录解析。
#   生成的文件按包路径放:<输出目录>/vela/remote/v1/remote.pb.swift 与 remote.grpc.swift。
set -euo pipefail

if (( $# > 1 )); then
  echo "用法: $0 [输出目录]" >&2
  exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/Sources/RemoteBridgeProto}"
proto="vela/remote/v1/remote.proto"

for tool in protoc protoc-gen-swift protoc-gen-grpc-swift-2; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "找不到 $tool:先 brew install protobuf swift-protobuf protoc-gen-grpc-swift" >&2
    exit 1
  fi
done

mkdir -p "$out"
out="$(cd "$out" && pwd)"

protoc --proto_path="$root/proto" \
  --plugin=protoc-gen-swift="$(command -v protoc-gen-swift)" \
  --swift_out="$out" --swift_opt=Visibility=Public \
  --plugin=protoc-gen-grpc-swift-2="$(command -v protoc-gen-grpc-swift-2)" \
  --grpc-swift-2_out="$out" --grpc-swift-2_opt=Visibility=Public \
  "$root/proto/$proto"

echo "已生成到 $out/${proto:h}"
