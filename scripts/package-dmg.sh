#!/usr/bin/env bash
set -euo pipefail

# Mosa 本地与 CI 通用无证书打包脚本（ad-hoc 签名 -> DMG + ZIP + SHA256SUMS）

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION=""
OUTPUT_DIR="$REPO_ROOT/dist"
APP_PATH=""
SIGN_IDENTITY="${MOSA_SIGN_IDENTITY:--}"

usage() {
    cat <<'EOF'
用法: scripts/package-dmg.sh [选项]

选项:
  --version <ver>         指定产物版本号（默认从当前 Git tag 提取，或回退为 0.1.0）
  --output-dir <dir>      指定输出目录（默认: dist）
  --app-path <path>       指定已构建的 Mosa.app 路径（未指定时自动执行 Release 构建）
  --sign-identity <name>  指定签名身份（默认 "-" 即无证书 ad-hoc；本机可传 "Mosa Local CodeSign" 保持权限持久化）
  -h, --help              显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "error: --version requires an argument" >&2; exit 1; }
            VERSION="$2"
            shift 2
            ;;
        --output-dir)
            [[ $# -ge 2 ]] || { echo "error: --output-dir requires an argument" >&2; exit 1; }
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --app-path)
            [[ $# -ge 2 ]] || { echo "error: --app-path requires an argument" >&2; exit 1; }
            APP_PATH="$2"
            shift 2
            ;;
        --sign-identity)
            [[ $# -ge 2 ]] || { echo "error: --sign-identity requires an argument" >&2; exit 1; }
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ -z "$VERSION" ]]; then
    if git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        TAG_VER="$(git -C "$REPO_ROOT" describe --tags --exact-match 2>/dev/null || true)"
        VERSION="${TAG_VER#v}"
    fi
    VERSION="${VERSION:-0.1.0}"
fi

# 规范化输出目录为绝对路径
if [[ "$OUTPUT_DIR" != /* ]]; then
    OUTPUT_DIR="$REPO_ROOT/$OUTPUT_DIR"
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mosa-package.XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 未传入 --app-path 时，自动使用 ad-hoc 签名执行 Release 构建
if [[ -z "$APP_PATH" ]]; then
    if [[ ! -d "$REPO_ROOT/Mosa.xcworkspace" ]]; then
        if [[ -f "$REPO_ROOT/Tuist/Package.swift" && ! -d "$REPO_ROOT/Tuist/.build" ]]; then
            echo "正在解析外部 SPM 依赖..."
            (cd "$REPO_ROOT" && tuist install)
        fi
        echo "正在生成 Xcode 工程..."
        (cd "$REPO_ROOT" && tuist generate --no-open)
    fi

    # 将版本号主干同步写入 MARKETING_VERSION，确保包内 Info.plist 与发布版本一致
    MARKETING_VER="${VERSION%%-*}"
    EXTRA_XCODE_ARGS=()
    if [[ "$MARKETING_VER" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        EXTRA_XCODE_ARGS+=(MARKETING_VERSION="$MARKETING_VER")
    fi

    DERIVED_DATA_DIR="$TMP_DIR/DerivedData"
    echo "正在使用签名身份 (${SIGN_IDENTITY}) 构建 Release 版本 Mosa.app..."
    (
        cd "$REPO_ROOT"
        xcodebuild build \
            -workspace Mosa.xcworkspace \
            -scheme Mosa \
            -configuration Release \
            -destination "platform=macOS,arch=arm64" \
            -derivedDataPath "$DERIVED_DATA_DIR" \
            ARCHS=arm64 \
            SYMROOT="$DERIVED_DATA_DIR/Build/Products" \
            OBJROOT="$DERIVED_DATA_DIR/Build/Intermediates.noindex" \
            CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
            CODE_SIGNING_REQUIRED=NO \
            ${EXTRA_XCODE_ARGS[@]+"${EXTRA_XCODE_ARGS[@]}"}
    )
    APP_PATH="$DERIVED_DATA_DIR/Build/Products/Release/Mosa.app"
fi

if [[ ! -d "$APP_PATH" ]]; then
    echo "error: Mosa.app not found at $APP_PATH" >&2
    exit 1
fi

# 准备打包暂存目录（如传入外部 --app-path 且指定了非 ad-hoc 签名身份，则对暂存副本执行重签）
STAGING_DIR="$TMP_DIR/staging"
mkdir -p "$STAGING_DIR" "$OUTPUT_DIR"
ditto "$APP_PATH" "$STAGING_DIR/Mosa.app"
STAGED_APP="$STAGING_DIR/Mosa.app"

if [[ "$SIGN_IDENTITY" != "-" ]]; then
    CURRENT_SIGN_INFO="$(codesign -dvv "$STAGED_APP" 2>&1 || true)"
    if ! grep -q "^Authority=${SIGN_IDENTITY}$" <<<"$CURRENT_SIGN_INFO"; then
        echo "正在使用本地签名身份 (${SIGN_IDENTITY}) 重签暂存 Mosa.app..."
        if [[ -d "$STAGED_APP/Contents/Frameworks" ]]; then
            find "$STAGED_APP/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0 | while IFS= read -r -d '' item; do
                codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp=none "$item"
            done
        fi
        codesign --force --sign "$SIGN_IDENTITY" --options runtime --preserve-metadata=entitlements --timestamp=none "$STAGED_APP"
    fi
fi

# 校验签名：默认 ad-hoc 模式严格确保无组织 TeamIdentifier 与外部证书；指定签名身份时校验完整性与证书主题匹配
echo "正在校验 Mosa.app 签名信息..."
codesign --verify --deep --strict "$STAGED_APP"
SIGN_INFO="$(codesign -dvv "$STAGED_APP" 2>&1)"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    if ! grep -q "TeamIdentifier=not set" <<<"$SIGN_INFO"; then
        echo "error: unexpected TeamIdentifier found in code signature" >&2
        echo "$SIGN_INFO" >&2
        exit 1
    fi
    if grep -q "^Authority=" <<<"$SIGN_INFO"; then
        echo "error: non-adhoc signing Authority found in code signature" >&2
        echo "$SIGN_INFO" >&2
        exit 1
    fi
    echo "签名校验通过：ad-hoc 签名，无组织 TeamIdentifier。"
else
    if ! grep -q "^Authority=${SIGN_IDENTITY}$" <<<"$SIGN_INFO"; then
        echo "error: expected signing Authority=${SIGN_IDENTITY}" >&2
        echo "$SIGN_INFO" >&2
        exit 1
    fi
    echo "签名校验通过：已使用指定签名身份 (${SIGN_IDENTITY})。"
fi

# 校验 MLX 着色器资源：确保 Mosa.app 内包含 mlx-swift 所需的 default.metallib
echo "正在校验 MLX Metal 着色器资源 (default.metallib)..."
METALLIB_PATH="$(find "$STAGED_APP" -name "default.metallib" -type f -print -quit)"
if [[ -z "$METALLIB_PATH" || ! -s "$METALLIB_PATH" ]]; then
    echo "error: default.metallib not found or empty inside $STAGED_APP (required by mlx-swift)" >&2
    exit 1
fi
echo "MLX 资源校验通过：$METALLIB_PATH"

ln -s /Applications "$STAGING_DIR/Applications"

DMG_NAME="Mosa-${VERSION}-arm64.dmg"
ZIP_NAME="Mosa-${VERSION}-arm64.zip"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
ZIP_PATH="$OUTPUT_DIR/$ZIP_NAME"

rm -f "$DMG_PATH" "$ZIP_PATH" "$OUTPUT_DIR/SHA256SUMS.txt"

echo "正在生成 DMG: $DMG_NAME"
hdiutil create \
    -volname "Mosa" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

echo "正在生成 ZIP: $ZIP_NAME"
ditto -c -k --sequesterRsrc --keepParent "$STAGING_DIR/Mosa.app" "$ZIP_PATH"

echo "正在生成 SHA256SUMS.txt..."
(
    cd "$OUTPUT_DIR"
    shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

echo "打包完成，产物位于: $OUTPUT_DIR"
ls -lh "$OUTPUT_DIR/$DMG_NAME" "$OUTPUT_DIR/$ZIP_NAME" "$OUTPUT_DIR/SHA256SUMS.txt"
