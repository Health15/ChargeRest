#!/bin/bash
# verify-daemon.sh BUILT OTHER
# Compares two chargerestd binaries with their code signatures removed (a release may be signed
# with a Developer ID, a local build is signed ad-hoc; the code itself must be byte-identical).
set -euo pipefail

BUILT="$1"
OTHER="$2"
if [ ! -f "$OTHER" ]; then
  echo "❌ Не найден $OTHER"
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -f "$WORK/built" "$WORK/other"; rmdir "$WORK"' EXIT
cp "$BUILT" "$WORK/built"
cp "$OTHER" "$WORK/other"
codesign --remove-signature "$WORK/built"
codesign --remove-signature "$WORK/other"

A="$(shasum -a 256 < "$WORK/built" | cut -d' ' -f1)"
B="$(shasum -a 256 < "$WORK/other" | cut -d' ' -f1)"
echo "собрано из исходников: $A"
echo "проверяемый файл:      $B"
if [ "$A" = "$B" ]; then
  echo "✅ Совпадает: служба собрана именно из этого кода"
else
  echo "❌ Не совпадает: другая версия кода или другой Xcode (нужный указан в README)"
  exit 1
fi
