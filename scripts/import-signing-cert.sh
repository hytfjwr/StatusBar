#!/usr/bin/env bash
# CI only: import a code-signing identity into a temporary keychain.
# Env:  SIGNING_CERTIFICATE_P12_BASE64  base64 of the .p12 file
#       SIGNING_CERTIFICATE_PASSWORD    password of the .p12 file
#       RUNNER_TEMP, GITHUB_ENV         provided by GitHub Actions
# Writes SIGN_IDENTITY (SHA-1 of the identity) and SIGNING_KEYCHAIN to $GITHUB_ENV.
# Never enable `set -x` here: it would print secrets.
set -euo pipefail

: "${SIGNING_CERTIFICATE_P12_BASE64:?SIGNING_CERTIFICATE_P12_BASE64 is required}"
: "${SIGNING_CERTIFICATE_PASSWORD:?SIGNING_CERTIFICATE_PASSWORD is required}"
: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${GITHUB_ENV:?GITHUB_ENV is required}"

KEYCHAIN="$RUNNER_TEMP/signing.keychain-db"
KEYCHAIN_PASSWORD="$(uuidgen)"
P12="$RUNNER_TEMP/signing.p12"

cleanup() {
    rm -f "$P12"
}
trap cleanup EXIT

security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"

printf '%s' "$SIGNING_CERTIFICATE_P12_BASE64" | base64 --decode > "$P12"
security import "$P12" -k "$KEYCHAIN" -P "$SIGNING_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null

# Put the temporary keychain first, keeping the existing search list.
existing=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%\"}"
    line="${line#\"}"
    if [ -n "$line" ]; then
        existing+=("$line")
    fi
done < <(security list-keychains -d user)
security list-keychains -d user -s "$KEYCHAIN" ${existing[@]+"${existing[@]}"}

rm -f "$P12"

# A self-signed certificate is not trusted, so it only shows up with
# -p codesigning when listing all identities (not only valid ones).
# Select it by SHA-1 instead of by name.
# The same identity can be listed twice (matching and valid sections), so dedupe by SHA-1.
identities="$(security find-identity -p codesigning "$KEYCHAIN" | grep -E '^[[:space:]]*[0-9]+\) [0-9A-F]{40} ' | awk '{print $2}' | sort -u || true)"
if [ -z "$identities" ]; then
    count=0
else
    count="$(printf '%s\n' "$identities" | wc -l | tr -d ' ')"
fi
if [ "$count" -ne 1 ]; then
    echo "error: expected exactly one signing identity in the p12, found $count" >&2
    exit 1
fi
sha1="$identities"

{
    echo "SIGN_IDENTITY=$sha1"
    echo "SIGNING_KEYCHAIN=$KEYCHAIN"
} >> "$GITHUB_ENV"

echo "Imported signing identity $sha1"
