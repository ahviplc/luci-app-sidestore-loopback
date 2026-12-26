#!/bin/sh
# Test only local artifacts in a disposable OpenWrt filesystem.
# Usage: test-apk.sh VERSION [unsigned|signed]
#   unsigned: install the plain .apk files with --allow-untrusted (development builds).
#   signed:   install from the signed APKv3 indexes with the feed public key,
#             never passing --allow-untrusted, and check that the same feed is
#             rejected when the key is absent or does not match.
# The mode defaults to signed when dist/taney-sidestore-loopback.pem exists.
set -eu
root=$(mktemp -d)
trap 'sudo rm -rf "$root"' EXIT
sudo tar -xzf "$RUNNER_TEMP/openwrt.tar.gz" -C "$root"
# A second, unrelated public key proves the feed is bound to its own signing key.
openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null |
    openssl ec -pubout -out dist/other-key.pem 2>/dev/null
sudo cp -R dist "$root/dist"
mode=${2:-}
if [ -z "$mode" ]; then
    if [ -f dist/taney-sidestore-loopback.pem ]; then mode=signed; else mode=unsigned; fi
fi
case $mode in
    signed) test -f dist/taney-sidestore-loopback.pem && test -f dist/packages.adb ;;
    unsigned) ;;
    *) echo "Unknown mode: $mode" >&2; exit 2 ;;
esac
echo "Testing $mode APK artifacts for version $1"
checksum=$(sha256sum root/etc/config/sidestore_loopback)
sudo chroot "$root" /bin/sh -s -- "$1" "${checksum%% *}" "$mode" <<'OPENWRT'
set -eu
version=$1
default_checksum=$2
mode=$3
name=luci-app-sidestore-loopback
config=/etc/config/sidestore_loopback
status=/www/luci-static/resources/sidestore_loopback/status.js
repo=/tmp/sidestore.list
pubkey=/dist/taney-sidestore-loopback.pem
keyname=/etc/apk/keys/taney-sidestore-loopback.pem
mkdir -p /var/lock
: > "$repo"

install_pkg() {
    if [ "$mode" = signed ]; then
        apk --repositories-file "$repo" "$@"
    else
        apk --repositories-file "$repo" --allow-untrusted "$@"
    fi
}

if [ "$mode" = signed ]; then
    # The signed feed must be refused before its public key is trusted.
    echo /dist/packages.adb > "$repo"
    if apk --repositories-file "$repo" add "$name" > /tmp/nokey.log 2>&1; then
        echo "Signed feed installed without its public key" >&2
        exit 1
    fi
    grep -q "UNTRUSTED signature" /tmp/nokey.log
    if apk info -e "$name"; then
        echo "Package was installed from an untrusted feed" >&2
        exit 1
    fi
    echo "OK: signed feed rejected without the public key"
    cp "$pubkey" "$keyname"
fi

# Exercise the feed with signature checks, or install unsigned files directly.
if [ "$mode" = signed ]; then
    echo /dist/old/test.adb > "$repo"
    install_pkg add "$name"
else
    install_pkg add "/dist/old/$name-0-r1.apk"
fi
apk --repositories-file "$repo" info -e "$name=0-r1"
test "$(grep -Fxc "$status" /etc/sysupgrade.conf)" = 1
# Simulate an upgrade from a version that did not register the status module.
grep -Fvx "$status" /etc/sysupgrade.conf > /tmp/previous.conf
cp /tmp/previous.conf /etc/sysupgrade.conf
echo '# Preserve on upgrade' >> "$config"
cp "$config" /tmp/expected
if [ "$mode" = signed ]; then
    echo /dist/test.adb > "$repo"
    install_pkg upgrade "$name"
else
    install_pkg add "/dist/$name-$version.apk"
fi
cmp /tmp/expected "$config"
apk --repositories-file "$repo" info -e "$name=$version"
# sysupgrade expects the original package checksum even after a local edit.
grep -Fxq "$config $default_checksum" "/lib/apk/packages/$name.conffiles_static"
test -x /etc/init.d/sidestore-loopback
test -s /www/luci-static/resources/view/sidestore-loopback/overview.js
test -s "$status"
test "$(grep -Fxc "$status" /etc/sysupgrade.conf)" = 1
grep -Fxq "$config" /etc/sysupgrade.conf
apk --repositories-file "$repo" del "$name"
test ! -e /etc/init.d/sidestore-loopback
test ! -e "$status"
if grep -Fxq -e "$config" -e "$status" /etc/sysupgrade.conf; then
    echo "Stale sysupgrade entry" >&2
    exit 1
fi

if [ "$mode" = signed ]; then
    # Fresh install straight from the published index (packages.adb), as users do.
    echo /dist/packages.adb > "$repo"
    install_pkg add "$name"
    apk --repositories-file "$repo" info -e "$name=$version"
    test -x /etc/init.d/sidestore-loopback
    echo "OK: installed $name=$version from signed packages.adb without --allow-untrusted"
    apk --repositories-file "$repo" del "$name"

    # A different trusted key must not validate this feed.
    rm -f "$keyname" /tmp/apk-cache-cleared
    rm -rf /var/cache/apk /tmp/cache/apk
    cp /dist/other-key.pem "$keyname"
    if apk --repositories-file "$repo" add "$name" > /tmp/wrongkey.log 2>&1; then
        echo "Signed feed installed with a non-matching public key" >&2
        exit 1
    fi
    if apk info -e "$name"; then
        echo "Package was installed with a non-matching public key" >&2
        exit 1
    fi
    echo "OK: signed feed rejected with a non-matching public key"
    rm -f "$keyname"
fi
OPENWRT
