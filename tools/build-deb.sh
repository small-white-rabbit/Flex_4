#!/bin/sh
set -eu

clean=0
if [ "${1:-}" = "--clean" ]; then
  clean=1
  shift
fi
if [ "$#" -ne 0 ]; then
  echo "Usage: $0 [--clean]" >&2
  exit 2
fi

if [ -z "${THEOS:-}" ]; then
  echo "THEOS is not set. Install Theos and export THEOS before building." >&2
  exit 1
fi

: "${ARCHS:=arm64}"
export ARCHS

# 默认保留 .theos/obj，让 Make 只重编译发生变化的源文件。
if [ "$clean" -eq 1 ]; then
  echo "Cleaning FLEXing build outputs"
  make clean ARCHS="$ARCHS"
fi

echo "Building FLEXing with ARCHS=$ARCHS (incremental; use --clean for a full rebuild)"
make package ARCHS="$ARCHS"

echo "Built packages:"
ls -1 packages/*.deb
