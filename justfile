set shell := ["bash", "-euo", "pipefail", "-c"]

# 列出所有可用命令
default:
    @just --list

# 安装 Tuist 外部 SPM 依赖
install:
    tuist install

# 生成 Xcode 工程与 Workspace
generate:
    tuist generate --no-open

# 一键安装外部依赖并生成 Xcode 工程
setup: install generate

# 使用 ad-hoc 签名构建 Debug 版本
build: generate
    xcodebuild build \
        -workspace Blink.xcworkspace \
        -scheme Blink \
        -configuration Debug \
        -destination 'platform=macOS,arch=arm64' \
        CODE_SIGN_IDENTITY="-" \
        CODE_SIGNING_REQUIRED=NO

# 使用 ad-hoc 签名构建 Release 版本
build-release: generate
    xcodebuild build \
        -workspace Blink.xcworkspace \
        -scheme Blink \
        -configuration Release \
        -destination 'platform=macOS,arch=arm64' \
        CODE_SIGN_IDENTITY="-" \
        CODE_SIGNING_REQUIRED=NO

# 运行全部单元测试（含 60 秒单测超时限制）
test: generate
    xcodebuild test \
        -workspace Blink.xcworkspace \
        -scheme Blink \
        -destination 'platform=macOS,arch=arm64' \
        -test-timeouts-enabled YES \
        -default-test-execution-time-allowance 60 \
        -maximum-test-execution-time-allowance 60 \
        CODE_SIGN_IDENTITY="-" \
        CODE_SIGNING_REQUIRED=NO

# 构建并打包无证书 DMG 与 SHA256SUMS
package version="0.1.0" output_dir="dist":
    ./scripts/package-dmg.sh --version "{{version}}" --output-dir "{{output_dir}}"

# 在本机登录钥匙串创建个人自签名代码签名证书（避免本地替换 App 时重复授权 TCC）
setup-local-sign identity="Blink Local CodeSign":
    ./scripts/setup-local-codesign.sh "{{identity}}"

# 使用本机自签名证书构建并打包（替换 /Applications/Blink.app 时保留录屏与辅助功能权限）
package-local version="0.1.0" output_dir="dist" identity="Blink Local CodeSign":
    ./scripts/package-dmg.sh --version "{{version}}" --output-dir "{{output_dir}}" --sign-identity "{{identity}}"

# 清理生成工程、构建缓存与打包产物
clean:
    rm -rf Derived DerivedData dist *.xcodeproj *.xcworkspace
