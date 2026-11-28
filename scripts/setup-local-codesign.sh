#!/usr/bin/env bash
set -euo pipefail

# 在本机登录钥匙串创建一张个人自签名代码签名证书，避免本地反复构建替换 Blink.app 时
# macOS TCC（录屏与系统录音 / 辅助功能）因 ad-hoc cdhash 变化要求重复授权。
# 该证书仅存放在本机钥匙串，绝不提交至代码仓库。

CERT_NAME="${1:-Blink Local CodeSign}"
KEYCHAIN_PATH="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$CERT_NAME" "$KEYCHAIN_PATH" >/dev/null 2>&1; then
    echo "本机登录钥匙串已存在证书：$CERT_NAME"
    echo "如需使用该证书本地签名打包，直接执行：just package-local"
    exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blink-cert.XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

OPENSSL_CFG="$TMP_DIR/codesign.cnf"
cat <<EOF > "$OPENSSL_CFG"
[req]
distinguished_name = req_dn
x509_extensions = v3_codesign
prompt = no

[req_dn]
CN = ${CERT_NAME}

[v3_codesign]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

echo "正在生成 10 年有效期自签名代码签名证书：${CERT_NAME}"
openssl req -x509 -newkey rsa:2048 -nodes \
    -days 3650 \
    -config "$OPENSSL_CFG" \
    -keyout "$TMP_DIR/dev.key" \
    -out "$TMP_DIR/dev.crt" \
    >/dev/null 2>&1

# 导出为 macOS 钥匙串兼容的 PKCS#12（兼容 OpenSSL 3 与 LibreSSL）
P12_PASS="blink-local-import"
if openssl pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
    openssl pkcs12 -export -legacy \
        -in "$TMP_DIR/dev.crt" \
        -inkey "$TMP_DIR/dev.key" \
        -out "$TMP_DIR/dev.p12" \
        -passout "pass:${P12_PASS}"
else
    openssl pkcs12 -export \
        -in "$TMP_DIR/dev.crt" \
        -inkey "$TMP_DIR/dev.key" \
        -out "$TMP_DIR/dev.p12" \
        -passout "pass:${P12_PASS}"
fi

echo "正在导入证书至登录钥匙串（$KEYCHAIN_PATH）..."
security import "$TMP_DIR/dev.p12" \
    -k "$KEYCHAIN_PATH" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo ""
echo "导入完成！请完成最后一步手动信任（仅需一次）："
echo "1. 打开「钥匙串访问」→ 左侧选择「登录」→ 底部选择「我的证书」或「证书」"
echo "2. 双击「${CERT_NAME}」→ 展开「信任」→ 将「代码签名」改为「始终信任」并输入系统密码保存"
echo "3. 之后使用以下命令打包并替换 /Applications/Blink.app，授权一次后即可永久保留权限："
echo "     just package-local 0.2.0"
echo "   （首次从 ad-hoc 切换至自签名证书前，建议先在终端清理一次旧 TCC 记录："
echo "     tccutil reset ScreenCapture dev.blink.app && tccutil reset Accessibility dev.blink.app ）"
