#!/usr/bin/env bash
# 测试构建：用固定证书编译 Debug，装到固定位置 ~/Applications/Peek Dev.app。
# 用法：tools/dev-install.sh [工程目录] [--open]，不传目录就用脚本所在的工程。
#
# 系统按"Bundle ID + 签名"记住屏幕录制、完全磁盘访问等授权。临时签名每次构建都会变，
# 同一个 Bundle ID 散落多份也会让系统设置里的开关对不上。所以测试版一律：
#   1. 用固定身份签名（默认 Peek Self-Signed；PEEK_SIGN_IDENTITY 可指定已有证书，
#      写在 Config/Signing.local.xcconfig，不进版本库，没有就自动建）
#   2. 只从 ~/Applications/Peek Dev.app 运行，每次覆盖；构建目录里的原件复制后删掉
# 这样授权一次，之后重新构建都不用再授权。证书见 docs/signing.md。

set -euo pipefail

dir=""
open_after=0
for arg in "$@"; do
  case "$arg" in
    --open) open_after=1 ;;
    *) dir="$arg" ;;
  esac
done
dir="${dir:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$dir"

identity="${PEEK_SIGN_IDENTITY:-Peek Self-Signed}"
bundle_id="cc.yuntianyou.peek.dev"
dest="$HOME/Applications/Peek Dev.app"
local_cfg="Config/Signing.local.xcconfig"

security find-identity -p codesigning | grep -q "\"$identity\"" \
  || { echo "错误：钥匙串里没有 \"$identity\" 证书，见 docs/signing.md" >&2; exit 1; }

if ! grep -qs "PEEK_SIGN_IDENTITY *= *$identity" "$local_cfg"; then
  mkdir -p "$(dirname "$local_cfg")"
  printf 'PEEK_SIGN_IDENTITY = %s\n' "$identity" > "$local_cfg"
  echo "已创建 $local_cfg"
fi

xcodegen generate --quiet
xcodebuild -project Peek.xcodeproj -scheme Peek -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$dir/DerivedData" -quiet build

built="$dir/DerivedData/Build/Products/Debug/Peek.app"
authority="$(codesign -dv --verbose=2 "$built" 2>&1 | grep '^Authority=' | head -1 || true)"
[ "$authority" = "Authority=$identity" ] \
  || { echo "错误：签名不是 ${identity}（${authority:-临时签名}），授权会失效" >&2; exit 1; }

# 只退出开发版（按 Bundle ID，不碰正式版和别的程序）
osascript -e "if application id \"$bundle_id\" is running then tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
for _ in $(seq 1 50); do
  osascript -e "application id \"$bundle_id\" is running" 2>/dev/null | grep -q true || break
  sleep 0.1
done

mkdir -p "$(dirname "$dest")"
rm -rf "$dest"
ditto "$built" "$dest"
# 删掉构建目录里的原件：同一个 Bundle ID 只留一份，免得 Spotlight、系统设置里选错。
# 中间产物还在，下次构建只是重新打包。
rm -rf "$built"
echo "已安装：${dest}（来自 ${dir}）"

[ "$open_after" = 1 ] && open "$dest"
exit 0
