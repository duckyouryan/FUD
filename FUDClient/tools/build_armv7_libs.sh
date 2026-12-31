#!/bin/bash
set -euo pipefail
proj=$(cd "$(dirname "$0")/.." && pwd)
libs=$proj/libs/armv7
sdk=$THEOS/sdks/iPhoneOS11.4.sdk
jobs=$(sysctl -n hw.ncpu 2>/dev/null || nproc)
flags="-marm -miphoneos-version-min=5.1 -isysroot$sdk"

header=$libs/include/openssl/opensslv.h
ver=$(sed -nE 's/.*OPENSSL_VERSION_TEXT[[:space:]]+"OpenSSL ([0-9]+\.[0-9]+\.[0-9]+[a-z]*).*/\1/p' "$header" | sed -n 1p)
if [[ $ver == 1.* ]]; then
	tag=OpenSSL_${ver//./_}
else
	ver=$(sed -nE 's/.*OPENSSL_VERSION_STR[[:space:]]+"([0-9.]+)".*/\1/p' "$header")
	tag=openssl-$ver
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/openssl" "$tmp/fdk" "$tmp/obj" "$libs/thumb"
for f in libssl.a libcrypto.a libfdk-aac.a; do
	[[ -f $libs/thumb/$f ]] || cp "$libs/$f" "$libs/thumb/$f"
done

echo "==> OpenSSL $ver"
curl -fsSL "https://github.com/openssl/openssl/archive/refs/tags/$tag.tar.gz" | tar xz -C "$tmp/openssl" --strip-components=1
cd "$tmp/openssl"
./Configure ios-xcrun no-shared no-asm no-async no-tests $flags >/dev/null
make -j"$jobs" build_libs >"$tmp/openssl.log" 2>&1 || { sed -n '/error/,+5p' "$tmp/openssl.log"; exit 1; }
cp libssl.a libcrypto.a "$libs/"
cp include/openssl/*.h "$libs/include/openssl/"

echo "==> fdk-aac 2.0.3"
curl -fsSL https://github.com/mstorsjo/fdk-aac/archive/refs/tags/v2.0.3.tar.gz | tar xz -C "$tmp/fdk" --strip-components=1
dirs="libAACdec libFDK libSYS libPCMutils libSBRdec libMpegTPDec libArithCoding libDRCdec libSACdec"
includes=
for d in $dirs libMpegTPEnc libSBRenc libAACenc libSACenc; do
	includes="$includes -I$tmp/fdk/$d/include"
done
for d in $dirs; do
	for f in "$tmp/fdk/$d/src/"*.cpp; do
		xcrun clang++ -arch armv7 $flags -Os -fno-exceptions -fno-rtti -ffunction-sections -fdata-sections \
			$includes -c "$f" -o "$tmp/obj/$(basename "$f").o"
	done
done
xcrun libtool -static -o "$libs/libfdk-aac.a" "$tmp/obj/"*.o
echo "==> armv7: libssl, libcrypto, libfdk-aac собраны в ARM"
