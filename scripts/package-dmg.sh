#!/usr/bin/env bash
set -euo pipefail

# Blink 本地与 CI 通用无证书打包脚本（ad-hoc 签名 -> DMG + SHA256SUMS）

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION=""
OUTPUT_DIR="$REPO_ROOT/dist"
APP_PATH=""
SIGN_IDENTITY="${BLINK_SIGN_IDENTITY:--}"
SIGN_KEYCHAIN="${BLINK_SIGN_KEYCHAIN:-}"

usage() {
    cat <<'EOF'
用法: scripts/package-dmg.sh [选项]

选项:
  --version <ver>         指定产物版本号（默认从当前 Git tag 提取，或回退为 0.1.0）
  --output-dir <dir>      指定输出目录（默认: dist）
  --app-path <path>       指定已构建的 Blink.app 路径（未指定时自动执行 Release 构建）
  --sign-identity <name>  指定签名身份（默认 "-" 即无证书 ad-hoc；传入自签名证书 CN 如 "Blink Local CodeSign" 可固定签名身份，持久化 Keychain 与 TCC 权限）
  --keychain <path>       指定包含签名证书的钥匙串路径（CI 临时钥匙串场景使用）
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
        --keychain)
            [[ $# -ge 2 ]] || { echo "error: --keychain requires an argument" >&2; exit 1; }
            SIGN_KEYCHAIN="$2"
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

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blink-package.XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 未传入 --app-path 时，自动使用 ad-hoc 签名执行 Release 构建
if [[ -z "$APP_PATH" ]]; then
    if [[ ! -d "$REPO_ROOT/Blink.xcworkspace" ]]; then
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
    # 构建阶段统一采用 ad-hoc 签名，避免在无根信任的临时 CI 钥匙串下被 xcodebuild 拒绝；
    # 若指定了自签名证书，将在后续暂存阶段统一以固定 Designated Requirement 精确重签全部二进制。
    echo "正在构建 Release 版本 Blink.app..."
    (
        cd "$REPO_ROOT"
        xcodebuild build \
            -workspace Blink.xcworkspace \
            -scheme Blink \
            -configuration Release \
            -destination "platform=macOS,arch=arm64" \
            -derivedDataPath "$DERIVED_DATA_DIR" \
            ARCHS=arm64 \
            SYMROOT="$DERIVED_DATA_DIR/Build/Products" \
            OBJROOT="$DERIVED_DATA_DIR/Build/Intermediates.noindex" \
            CODE_SIGN_IDENTITY="-" \
            CODE_SIGNING_REQUIRED=NO \
            ${EXTRA_XCODE_ARGS[@]+"${EXTRA_XCODE_ARGS[@]}"}
    )
    APP_PATH="$DERIVED_DATA_DIR/Build/Products/Release/Blink.app"
fi

if [[ ! -d "$APP_PATH" ]]; then
    echo "error: Blink.app not found at $APP_PATH" >&2
    exit 1
fi

# 准备打包暂存目录
STAGING_DIR="$TMP_DIR/staging"
mkdir -p "$STAGING_DIR" "$OUTPUT_DIR"
ditto "$APP_PATH" "$STAGING_DIR/Blink.app"
STAGED_APP="$STAGING_DIR/Blink.app"

if [[ "$SIGN_IDENTITY" != "-" ]]; then
    CERT_LOOKUP_ARGS=(-c "$SIGN_IDENTITY" -Z)
    if [[ -n "$SIGN_KEYCHAIN" ]]; then
        CERT_LOOKUP_ARGS+=("$SIGN_KEYCHAIN")
    fi
    CERT_SHA1="$(security find-certificate "${CERT_LOOKUP_ARGS[@]}" 2>/dev/null | awk '/SHA-1 hash:/ {print tolower($3); exit}')"
    if [[ -z "$CERT_SHA1" || ! "$CERT_SHA1" =~ ^[0-9a-f]{40}$ ]]; then
        echo "error: failed to resolve SHA-1 fingerprint for certificate '${SIGN_IDENTITY}'" >&2
        exit 1
    fi

    APP_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$STAGED_APP/Contents/Info.plist" 2>/dev/null || echo 'dev.blink.app')"
    KEYCHAIN_FLAGS=()
    if [[ -n "$SIGN_KEYCHAIN" ]]; then
        KEYCHAIN_FLAGS+=(--keychain "$SIGN_KEYCHAIN")
    fi

    # 显式写入绑定 Bundle ID + 叶子证书 SHA-1 的稳定 Designated Requirement，
    # 防止在未预信任证书的 CI Runner 上退化为随每次构建变化的 cdhash（否则 Keychain ACL 与 TCC 权限每次更新都会失效）。
    echo "正在使用证书 (${SIGN_IDENTITY}, SHA-1: ${CERT_SHA1}) 签名暂存 Blink.app..."
    if [[ -d "$STAGED_APP/Contents/Frameworks" ]]; then
        find "$STAGED_APP/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0 | while IFS= read -r -d '' item; do
            ITEM_DR="=designated => certificate leaf = H\"${CERT_SHA1}\""
            if [[ -f "$item/Resources/Info.plist" ]]; then
                ITEM_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$item/Resources/Info.plist" 2>/dev/null || true)"
                if [[ -n "$ITEM_ID" ]]; then
                    ITEM_DR="=designated => identifier \"${ITEM_ID}\" and certificate leaf = H\"${CERT_SHA1}\""
                fi
            fi
            codesign --force --sign "$CERT_SHA1" ${KEYCHAIN_FLAGS[@]+"${KEYCHAIN_FLAGS[@]}"} \
                --options runtime --timestamp=none --requirements "$ITEM_DR" "$item"
        done
    fi

    APP_DR="=designated => identifier \"${APP_BUNDLE_ID}\" and certificate leaf = H\"${CERT_SHA1}\""
    codesign --force --sign "$CERT_SHA1" ${KEYCHAIN_FLAGS[@]+"${KEYCHAIN_FLAGS[@]}"} \
        --options runtime --preserve-metadata=entitlements --timestamp=none \
        --requirements "$APP_DR" "$STAGED_APP"
fi

# 校验签名：默认 ad-hoc 模式严格确保无组织 TeamIdentifier 与外部证书；指定签名身份时校验完整性、证书主题与稳定 Designated Requirement
echo "正在校验 Blink.app 签名信息..."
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
    DR_INFO="$(codesign -d -r - "$STAGED_APP" 2>&1)"
    if grep -q "cdhash" <<<"$DR_INFO" || ! grep -q "certificate leaf = H\"" <<<"$DR_INFO"; then
        echo "error: designated requirement is not pinned to certificate leaf (would break Keychain/TCC persistence)" >&2
        echo "$DR_INFO" >&2
        exit 1
    fi
    echo "签名校验通过：已使用稳定证书 (${SIGN_IDENTITY})，Designated Requirement 已锁定证书指纹。"
fi

# 校验 MLX 着色器资源：确保 Blink.app 内包含 mlx-swift 所需的 default.metallib
echo "正在校验 MLX Metal 着色器资源 (default.metallib)..."
METALLIB_PATH="$(find "$STAGED_APP" -name "default.metallib" -type f -print -quit)"
if [[ -z "$METALLIB_PATH" || ! -s "$METALLIB_PATH" ]]; then
    echo "error: default.metallib not found or empty inside $STAGED_APP (required by mlx-swift)" >&2
    exit 1
fi
echo "MLX 资源校验通过：$METALLIB_PATH"

ln -s /Applications "$STAGING_DIR/Applications"

DMG_NAME="Blink-${VERSION}-arm64.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"

rm -f "$DMG_PATH" "$OUTPUT_DIR/SHA256SUMS.txt"

echo "正在生成 DMG: $DMG_NAME"
hdiutil create \
    -volname "Blink" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

echo "正在生成 SHA256SUMS.txt..."
(
    cd "$OUTPUT_DIR"
    shasum -a 256 "$DMG_NAME" > SHA256SUMS.txt
)

echo "打包完成，产物位于: $OUTPUT_DIR"
ls -lh "$OUTPUT_DIR/$DMG_NAME" "$OUTPUT_DIR/SHA256SUMS.txt"
