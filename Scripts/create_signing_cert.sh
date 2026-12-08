#!/bin/bash
# 创建一个本地自签名代码签名证书。
#
# 为什么需要：ad-hoc 签名的指定要求是 cdhash，每次重建都会变，macOS 会把重建后的
# app 当成新应用。固定签名身份可用于对比两次构建的指定要求并实测升级后的访问权限。
#
# 这是本地开发用证书，不能替代 Developer ID，也无法通过公证。
#
# 用法：Scripts/create_signing_cert.sh [证书名]
# 默认证书名：SpaceHelper Local Signing
set -euo pipefail

CERT_NAME="${1:-SpaceHelper Local Signing}"
KEYCHAIN="${SIGN_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

has_identity() {
    security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "\"$CERT_NAME\"" >/dev/null
}

if has_identity; then
    printf 'valid signing identity already exists: %s\n' "$CERT_NAME"
    exit 0
fi
if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    printf 'found a certificate matching %s but no valid signing identity; check its private key, expiry and code-signing trust\n' "$CERT_NAME" >&2
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/space-helper-cert.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# codeSigning 扩展密钥用法是必须的，否则 security 不会把它当签名身份
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
    -subj "/CN=$CERT_NAME" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "basicConstraints=critical,CA:false" 2>/dev/null

# macOS 的 security import 不接受 OpenSSL 3 默认的 AES-256/SHA-256 PKCS#12，
# 必须用传统 PBE 编码
openssl pkcs12 -export -out "$WORK/id.p12" \
    -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -passout pass:spacehelper \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 2>/dev/null

security import "$WORK/id.p12" -k "$KEYCHAIN" -P spacehelper -T /usr/bin/codesign >/dev/null
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"

if ! has_identity; then
    printf 'certificate imported but no valid code-signing identity is available: %s\n' "$CERT_NAME" >&2
    exit 1
fi
printf 'created signing identity: %s\n' "$CERT_NAME"
printf 'keychain: %s\n' "$KEYCHAIN"
printf '\nnext: Scripts/package_app.sh (it will pick this identity up automatically)\n'
printf 'remove later: security delete-identity -c "%s" "%s"\n' "$CERT_NAME" "$KEYCHAIN"
