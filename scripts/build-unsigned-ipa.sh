#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

BUILD_DIR="$ROOT_DIR/build"
DERIVED_DIR="$BUILD_DIR/DerivedData"
STAGE_DIR="$BUILD_DIR/stage"
IPA_NAME="Legado-iOS-v0.1.29-bundled-unsigned.ipa"
IPA_PATH="$BUILD_DIR/$IPA_NAME"

rm -rf "$BUILD_DIR"
mkdir -p "$STAGE_DIR/Payload"

echo "[1/5] Validate bundled JSON resources"
python3 -m json.tool App/Resources/bundledBookSources.json >/dev/null
python3 -m json.tool App/Resources/txtTocRule.json >/dev/null
python3 -m json.tool App/Resources/retiredHttpTTS.json >/dev/null
plutil -lint Legado.xcodeproj/project.pbxproj

echo "[2/5] Build unsigned Release ARM64 Legado.app (-Osize, dead code stripping)"
xcodebuild \
  -project Legado.xcodeproj \
  -scheme Legado \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DIR" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  SWIFT_OPTIMIZATION_LEVEL=-Osize \
  DEAD_CODE_STRIPPING=YES \
  COMPILER_INDEX_STORE_ENABLE=NO \
  build

APP_PATH="$DERIVED_DIR/Build/Products/Release-iphoneos/Legado.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

echo "[3/5] Stage pure unsigned app bundle"
cp -R "$APP_PATH" "$STAGE_DIR/Payload/Legado.app"
rm -rf "$STAGE_DIR/Payload/Legado.app/_CodeSignature"

if [[ ! -f "$STAGE_DIR/Payload/Legado.app/bundledBookSources.json" ]]; then
  echo "ERROR: bundledBookSources.json missing from Legado.app bundle!" >&2
  exit 1
fi

echo "[4/5] Pack IPA with ZIP_STORED and main executable before Assets.car (E-Sign / 全能签 compatible)"
python3 - <<'PY'
import json
import os
import pathlib
import sys
import zipfile

stage = pathlib.Path("build/stage")
app_dir = stage / "Payload" / "Legado.app"
out_ipa = pathlib.Path("build/Legado-iOS-v0.1.29-bundled-unsigned.ipa")

# Collect all relative paths under Payload/
all_files = []
for root, _, files in os.walk(app_dir):
    for fn in files:
        p = pathlib.Path(root) / fn
        rel = p.relative_to(stage).as_posix()
        all_files.append((rel, p))

priority = [
    "Payload/Legado.app/Info.plist",
    "Payload/Legado.app/Legado",
]

def sort_key(item):
    rel = item[0]
    if rel in priority:
        return (0, priority.index(rel), rel)
    if rel == "Payload/Legado.app/bundledBookSources.json":
        return (1, 0, rel)
    if rel == "Payload/Legado.app/PkgInfo":
        return (1, 1, rel)
    if rel.startswith("Payload/Legado.app/Frameworks/"):
        return (3, 0, rel)
    if rel == "Payload/Legado.app/Assets.car":
        return (4, 0, rel)
    return (2, 0, rel)

all_files.sort(key=sort_key)

with zipfile.ZipFile(out_ipa, "w", compression=zipfile.ZIP_STORED, allowZip64=True) as zf:
    for rel, path in all_files:
        data = path.read_bytes()
        zi = zipfile.ZipInfo(rel)
        zi.compress_type = zipfile.ZIP_STORED
        zi.extra = b""
        mode = 0o755 if (os.access(path, os.X_OK) or rel == "Payload/Legado.app/Legado") else 0o644
        zi.external_attr = (0o100000 | mode) << 16
        zf.writestr(zi, data, compress_type=zipfile.ZIP_STORED)

# Audit packed IPA
with zipfile.ZipFile(out_ipa, "r") as zf:
    infos = zf.infolist()
    names = [i.filename for i in infos]
    bad_comp = [i.filename for i in infos if i.compress_type != zipfile.ZIP_STORED or i.compress_size != i.file_size]
    if bad_comp:
        raise SystemExit(f"ERROR: Non-stored entries found: {bad_comp[:10]}")
    idx_info = names.index("Payload/Legado.app/Info.plist")
    idx_bin = names.index("Payload/Legado.app/Legado")
    idx_assets = names.index("Payload/Legado.app/Assets.car") if "Payload/Legado.app/Assets.car" in names else len(names)
    if not (idx_info < idx_bin < idx_assets):
        raise SystemExit(f"ERROR: Invalid ordering info={idx_info}, bin={idx_bin}, assets={idx_assets}")
    bundled = json.loads(zf.read("Payload/Legado.app/bundledBookSources.json").decode("utf-8"))
    if not isinstance(bundled, list) or len(bundled) == 0:
        raise SystemExit("ERROR: bundledBookSources.json invalid or empty")
    print(f"IPA AUDIT OK: entries={len(infos)}, all ZIP_STORED, info={idx_info}, bin={idx_bin}, assets={idx_assets}, sources={len(bundled)}")
    print(f"IPA SIZE: {out_ipa.stat().st_size} bytes")
PY

echo "[5/5] Verify unpack with ditto and ad-hoc codesign on temp copy"
VERIFY_DIR="$BUILD_DIR/verify_unpack"
rm -rf "$VERIFY_DIR"
mkdir -p "$VERIFY_DIR"
ditto -xk "$IPA_PATH" "$VERIFY_DIR"
cmp -s "$STAGE_DIR/Payload/Legado.app/Legado" "$VERIFY_DIR/Payload/Legado.app/Legado"
codesign --force --sign - --deep "$VERIFY_DIR/Payload/Legado.app"
codesign --verify --strict --deep "$VERIFY_DIR/Payload/Legado.app"
rm -rf "$VERIFY_DIR"

shasum -a 256 "$IPA_PATH" > "$IPA_PATH.sha256"
cat "$IPA_PATH.sha256"
echo "BUILD COMPLETE: $IPA_PATH"
