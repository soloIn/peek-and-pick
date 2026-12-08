#!/bin/bash
# App target 的构建/测试入口。
#
# 为什么要包一层：编译器给宏插件分配进程时，会用 sandbox-exec 把插件服务端
# （swift-plugin-server）包进沙箱。本机当前的进程树里 sandbox_apply 一律返回
# EPERM（连裸的 sandbox-exec 都 exit 71），服务端起不来，前端收到空响应后报
#
#   external macro implementation type 'SwiftUIMacros.StateMacro' could not be
#   found for macro 'State()'; ...swift-plugin-server produced malformed response
#
# 这不是插件坏了。-plugin-path 让编译器在自己进程里加载同一批 .dylib，不拉服务端，
# 宏展开就正常了。命令行里能看到的差别是 -load-resolved-plugin 取代了
# -external-plugin-path。
#
# 核心层不受影响：swift test --package-path PeekPickCore 走的是工具链自带的
# 进程内插件（macOS host plugins），本来就不过沙箱这一关。
#
# 用法：scripts/app.sh build [xcodebuild 参数...]
#       scripts/app.sh test  [xcodebuild 参数...]
set -euo pipefail

ACTION="${1:-build}"
if [ "$ACTION" != "build" ] && [ "$ACTION" != "test" ]; then
    echo "用法: $0 [build|test] [xcodebuild 参数...]" >&2
    exit 64
fi
shift

cd "$(dirname "$0")/.."

PLUGINS="$(xcode-select -p)/Platforms/iPhoneOS.platform/Developer/usr/lib/swift/host/plugins"
if [ ! -d "$PLUGINS" ]; then
    echo "找不到宏插件目录: $PLUGINS" >&2
    exit 66
fi

exec xcodebuild "$ACTION" \
    -project PeekPick.xcodeproj \
    -scheme PeekPick \
    -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
    OTHER_SWIFT_FLAGS="\$(inherited) -plugin-path $PLUGINS" \
    "$@"
