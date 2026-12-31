#!/bin/bash
# Builds libfdk-aac.a (decoder only) for iOS armv7 and arm64 into libs/<arch>/
set -e
SRC=/tmp/fdk-aac-2.0.3
SDK=$THEOS/sdks/iPhoneOS11.4.sdk
PROJ="$(cd "$(dirname "$0")" && pwd)"

DECODER_DIRS="libAACdec libFDK libSYS libPCMutils libSBRdec libMpegTPDec libArithCoding libDRCdec libSACdec"

INCLUDES=""
for dir in $DECODER_DIRS libMpegTPEnc libSBRenc libAACenc libSACenc; do
  INCLUDES="$INCLUDES -I$SRC/$dir/include"
done

build_arch() {
  ARCH=$1
  MIN=$2
  OUT=/tmp/fdk-build-$ARCH
  rm -rf $OUT
  mkdir -p $OUT
  echo "==> Building fdk-aac for $ARCH"
  for dir in $DECODER_DIRS; do
    for f in $SRC/$dir/src/*.cpp; do
      obj=$OUT/$(basename $f).o
      clang++ -arch $ARCH -isysroot $SDK -miphoneos-version-min=$MIN \
        -Os -fno-exceptions -fno-rtti -ffunction-sections -fdata-sections \
        $INCLUDES -c $f -o $obj || exit 1
    done
  done
  libtool -static -o $OUT/libfdk-aac.a $OUT/*.o
  mkdir -p $PROJ/libs/$ARCH
  cp $OUT/libfdk-aac.a $PROJ/libs/$ARCH/
  echo "==> $ARCH: $(ls -la $PROJ/libs/$ARCH/libfdk-aac.a | awk '{print $5}') bytes"
}

build_arch armv7 8.0
build_arch arm64 8.0

# Flat merged include dir for the project Makefile
mkdir -p $PROJ/libs/fdk-include
for dir in $DECODER_DIRS; do
  cp $SRC/$dir/include/*.h $PROJ/libs/fdk-include/ 2>/dev/null || true
done
echo "==> Headers: $(ls $PROJ/libs/fdk-include | wc -l) files"
