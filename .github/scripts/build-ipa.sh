#!/usr/bin/env bash
# 一次编译出两个包：
#   BugLab_<版本>.ipa   —— ad-hoc 签名，签名里带 App Group，给 AltStore / SideStore 侧载。
#                         AltStore 这类重签工具按现有 entitlements 注册 App Group，不签就没 Group，
#                         worse_query 用不了。
#   BugLab_<版本>.tipa  —— ldid 伪签，带 container-required=false 越沙盒 entitlement，给巨魔（TrollStore）。
#                         装上后不走沙盒逃逸就能直接读写微信容器里的 cfg。
#
# 用法：.github/scripts/build-ipa.sh [输出目录]   （默认 build）
# build 号是 UTC+8 的月日时分。在 GitHub Actions 里会把 version、build、ipa、tipa 写进 GITHUB_OUTPUT。
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$(mkdir -p "${1:-$root/build}" && cd "${1:-$root/build}" && pwd)"
cd "$root"

command -v ldid >/dev/null || { echo "缺少 ldid（巨魔 tipa 要用它伪签），brew install ldid" >&2; exit 1; }

version="$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' project.yml)"
build="$(TZ=Asia/Shanghai date +%m%d%H%M)"
echo "==> Building BugLab $version ($build)"

# 工程文件由 project.yml 生成（仓库里不提交 .xcodeproj）。
command -v xcodegen >/dev/null || { echo "缺少 xcodegen，brew install xcodegen" >&2; exit 1; }
xcodegen generate -q
proj="$(sed -n 's/^name:[[:space:]]*\(.*\)$/\1/p' project.yml | head -1)"

derived="$(mktemp -d)"
stage="$(mktemp -d)"
trap 'rm -rf "$derived" "$stage"' EXIT

xcodebuild -quiet \
  -project "$proj.xcodeproj" \
  -scheme "$proj" \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$derived" \
  CURRENT_PROJECT_VERSION="$build" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build

product="$derived/Build/Products/Release-iphoneos/BugLab.app"

# ---- 侧载 IPA：ad-hoc 签名 + App Group ----
echo "==> IPA: ad-hoc 签名 + App Group"
ipa_dir="$(mktemp -d)"
mkdir -p "$ipa_dir/Payload"
ipa_app="$ipa_dir/Payload/BugLab.app"
cp -R "$product" "$ipa_app"
codesign -f -s - --entitlements BugLab.entitlements "$ipa_app"
python3 - "$ipa_app" <<'VERIFY'
import plistlib, subprocess, sys
app = sys.argv[1]
subprocess.run(["codesign", "--verify", "--strict", app], check=True)
raw = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True, check=True).stdout
groups = plistlib.loads(raw).get("com.apple.security.application-groups", [])
if not groups:
    raise SystemExit("签名里没有 App Group")
meta = subprocess.run(["codesign", "-dvv", app], capture_output=True, text=True, check=True).stderr
if "Signature=adhoc" not in meta or "TeamIdentifier=not set" not in meta:
    raise SystemExit("应为不带开发者身份的 ad-hoc 签名")
print("App Group:", ", ".join(groups))
VERIFY
ipa="$out/BugLab_$version.ipa"
(cd "$ipa_dir" && zip -qry "$ipa_dir/pack.ipa" Payload)
mv -f "$ipa_dir/pack.ipa" "$ipa"
rm -rf "$ipa_dir"
echo "==> Wrote $ipa"

# ---- 巨魔 tipa：ldid 伪签 + 越沙盒 entitlement ----
echo "==> tipa: ldid 伪签 + no-sandbox"
tipa_dir="$(mktemp -d)"
mkdir -p "$tipa_dir/Payload"
tipa_app="$tipa_dir/Payload/BugLab.app"
cp -R "$product" "$tipa_app"
ldid -S"$root/BugLab.tipa.entitlements" "$tipa_app/BugLab"
# 核对 entitlements 真的进了二进制。
python3 - "$tipa_app/BugLab" <<'VERIFY'
import plistlib, subprocess, sys
raw = subprocess.run(["ldid", "-e", sys.argv[1]], capture_output=True, check=True).stdout
ent = plistlib.loads(raw)
if ent.get("com.apple.private.security.no-sandbox") is not True:
    raise SystemExit("tipa 缺少 no-sandbox=true")
if ent.get("platform-application") is not True:
    raise SystemExit("tipa 缺少 platform-application=true")
if ent.get("com.apple.private.security.storage.AppDataContainers") is not True:
    raise SystemExit("tipa 缺少 AppDataContainers=true")
if not ent.get("com.apple.security.iokit-user-client-class"):
    raise SystemExit("tipa 缺少 IOKit 用户客户端例外（platform-application 下 GUI 要用）")
if not ent.get("com.apple.security.application-groups"):
    raise SystemExit("tipa 缺少 App Group")
print("巨魔 entitlements: no-sandbox + platform-application + 容器访问, App Group:",
      ", ".join(ent["com.apple.security.application-groups"]))
VERIFY
tipa="$out/BugLab_$version.tipa"
(cd "$tipa_dir" && zip -qry "$tipa_dir/pack.tipa" Payload)
mv -f "$tipa_dir/pack.tipa" "$tipa"
rm -rf "$tipa_dir"
echo "==> Wrote $tipa"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "version=$version"
    echo "build=$build"
    echo "ipa=$ipa"
    echo "tipa=$tipa"
  } >> "$GITHUB_OUTPUT"
fi
