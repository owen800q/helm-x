#!/usr/bin/env bash
# 构建 macOS 版：bin/helmx.app，并打包成 dist-release/helmx-<版本>-macos-<架构>.zip
#
# 与 build.sh（Linux）/ build.ps1（Windows）对应。必须在 macOS 上运行：
# Wails 的 macOS 后端走 cgo + Cocoa/WebKit，Linux/Windows 上无法直接交叉编译。
#
# 依赖：
#   - Xcode Command Line Tools（xcode-select --install）
#   - Go（go.mod 要求的版本）
#   - Node/npm
#   - wails3（用于生成前端绑定；缺失时若已有 frontend/bindings 也可继续）
#
# 用法：
#   bash scripts/build-macos.sh                # 本机架构（Intel 机器即 amd64）
#   ARCH=amd64 bash scripts/build-macos.sh     # Intel 版（在 Apple Silicon 上也能交叉编出）
#   ARCH=arm64 bash scripts/build-macos.sh     # Apple Silicon 版
#   ARCH=universal bash scripts/build-macos.sh # 通用二进制（amd64 + arm64，lipo 合并）
#   VERSION=0.4.1 bash scripts/build-macos.sh  # 覆盖版本号（默认取 wails.json 的 productVersion）
#   HELMX_ASSET_KEY=... bash scripts/build-macos.sh
#
# 产物：
#   bin/helmx.app                                   # 应用包（ad-hoc 签名）
#   dist-release/helmx-<版本>-macos-<架构>.zip       # 发布用压缩包
#
# 说明：未做 Developer ID 签名/公证。首次打开若提示「无法验证开发者」，
# 右键 → 打开，或执行：xattr -dr com.apple.quarantine /Applications/helmx.app

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

log() { printf '\033[1m[%s]\033[0m %s\n' "$1" "$2"; }

if [ "$(uname -s)" != "Darwin" ]; then
  echo "错误：此脚本只能在 macOS 上运行（Wails 的 macOS 后端需要 Cocoa/WebKit SDK）。" >&2
  exit 1
fi

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  x86_64) HOST_ARCH=amd64 ;;
  arm64)  HOST_ARCH=arm64 ;;
esac
ARCH="${ARCH:-$HOST_ARCH}"
case "$ARCH" in
  amd64|arm64|universal) ;;
  *) echo "错误：不支持的 ARCH=${ARCH}（可选 amd64 / arm64 / universal）。" >&2; exit 1 ;;
esac

if [ -z "${VERSION:-}" ]; then
  VERSION="$(sed -n 's/.*"productVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' wails.json | head -n1)"
fi
VERSION="${VERSION#v}"
: "${VERSION:?无法从 wails.json 读取 productVersion，请设置 VERSION}"

# 最低支持 macOS 12（Monterey），与 Info.plist 的 LSMinimumSystemVersion 一致
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"

# ── 0. 依赖检查 ──
log 1/5 "检查构建依赖"
for bin in go npm clang codesign ditto; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "错误：未找到 ${bin}。" >&2
    [ "$bin" = clang ] && echo "请先安装 Xcode Command Line Tools：xcode-select --install" >&2
    exit 1
  fi
done

# ── 1. 生成前端绑定（有 wails3 时）──
if command -v wails3 >/dev/null 2>&1; then
  log 2/5 "生成 Wails 前端绑定"
  wails3 generate bindings -clean=true -time-type=Date
elif [ ! -d frontend/bindings ]; then
  echo "错误：未找到 wails3，且 frontend/bindings 不存在。" >&2
  echo "请安装 wails3（go install github.com/wailsapp/wails/v3/cmd/wails3@<go.mod 中的版本>）后重试。" >&2
  exit 1
else
  log 2/5 "未找到 wails3，复用现有 frontend/bindings"
fi

# ── 2. 前端构建 ──
log 3/5 "前端构建（vue-tsc + vite）"
if [ ! -d frontend/node_modules ]; then
  (cd frontend && npm install)
fi
(cd frontend && npm run build)

# ── 3. Go 构建 ──
build_arch() {
  local goarch="$1" out="$2" cflag
  cflag="-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"
  [ "$goarch" = amd64 ] && cflag="$cflag -arch x86_64" || cflag="$cflag -arch arm64"
  GOOS=darwin GOARCH="$goarch" CGO_ENABLED=1 \
  CGO_CFLAGS="$cflag" CGO_LDFLAGS="$cflag" \
  go build \
    -tags production \
    -trimpath -buildvcs=false \
    -ldflags '-w -s' \
    -o "$out" .
}

mkdir -p bin
if [ "$ARCH" = universal ]; then
  log 4/5 "链接 bin/helmx（amd64 + arm64 → universal）"
  build_arch amd64 bin/helmx-amd64
  build_arch arm64 bin/helmx-arm64
  lipo -create -output bin/helmx bin/helmx-amd64 bin/helmx-arm64
  rm -f bin/helmx-amd64 bin/helmx-arm64
else
  log 4/5 "链接 bin/helmx（darwin/${ARCH}）"
  build_arch "$ARCH" bin/helmx
fi

# ── 4. 组装 .app 并打包 ──
log 5/5 "组装 bin/helmx.app 并打包"
APP=bin/helmx.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp bin/helmx "$APP/Contents/MacOS/helmx"
cp build/darwin/icons.icns "$APP/Contents/Resources/"
cp build/darwin/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# ad-hoc 签名：Apple Silicon 上未签名的二进制无法运行；Intel 上也能减少 Gatekeeper 摩擦
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

mkdir -p dist-release
ZIP="dist-release/helmx-${VERSION}-macos-${ARCH}.zip"
rm -f "$ZIP"
# ditto 保留扩展属性与签名；--keepParent 让解压出来就是 helmx.app
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
(cd dist-release && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")

echo
echo "完成：$APP"
echo "      $ZIP"
lipo -archs "$APP/Contents/MacOS/helmx" | sed 's/^/架构：/'
echo "运行：open $APP                              # 桌面窗口"
echo "      $APP/Contents/MacOS/helmx verify       # 自检"
echo "      $APP/Contents/MacOS/helmx proxy        # 无窗口代理"
