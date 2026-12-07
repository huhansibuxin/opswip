#!/bin/bash
# 对传进来的每个 deb：
#   1) 解包
#   2) 确保 dylib + plist 落在 /usr/lib/TweakInject（NathanLR + ElleKit 只从这里加载）
#   3) ldid -S 重签 dylib
#   4) 原路径重新打包（gzip）
# 两套变体（带日志 / 不带日志）共用本脚本。
set -e

if [ $# -eq 0 ]; then
  echo "usage: $0 <deb> [deb...]"
  exit 1
fi

for DEB in "$@"; do
  echo "=== repacking $DEB"
  WORK=$(mktemp -d)
  dpkg-deb -x "$DEB" "$WORK/root"
  dpkg-deb -e "$DEB" "$WORK/root/DEBIAN"

  SRC_DYLIB=$(find "$WORK/root" -name 'TrollGestureKiller.dylib' | head -1)
  [ -z "$SRC_DYLIB" ] && { echo "!! missing TrollGestureKiller.dylib in $DEB"; exit 1; }
  SRC_PLIST=$(find "$WORK/root" -name 'TrollGestureKiller.plist' | head -1)
  [ -z "$SRC_PLIST" ] && { echo "!! missing TrollGestureKiller.plist in $DEB"; exit 1; }

  DEST=$(dirname "$SRC_DYLIB")
  case "$DEST" in
    */usr/lib/TweakInject)
      echo "dylib already in TweakInject: $DEST"
      ;;
    *)
      DEST="$WORK/root/usr/lib/TweakInject"
      mkdir -p "$DEST"
      [ "$SRC_DYLIB" != "$DEST/TrollGestureKiller.dylib" ] && cp -f "$SRC_DYLIB" "$DEST/"
      [ "$SRC_PLIST" != "$DEST/TrollGestureKiller.plist" ] && cp -f "$SRC_PLIST" "$DEST/"
      echo "copied dylib+plist -> $DEST"
      ;;
  esac

  ldid -S "$DEST/TrollGestureKiller.dylib"
  echo "re-signed dylib"

  rm -f "$DEB"
  dpkg-deb -b -Z gzip "$WORK/root" "$DEB"
  echo "re-packed: $DEB ($(stat -f%z "$DEB") bytes)"
  rm -rf "$WORK"
done
