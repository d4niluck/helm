#!/bin/bash
# First install only. The builder pins a trusted catalog and release origin.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
here=$(cd "$(dirname "$0")" && pwd)
pin='3a050c37453e6a57e50b772a49e07ed02a59ec0852ab907a2d92e4284b3430e5'
origin='bundled'
catalog="$here/catalog.json"
support="$HOME/Library/Application Support"
profile="$support/Helm"
apps="$HOME/Applications"
work="$support/Helm.install-$pin"
cache="$work/cache"
mode=${1:-interactive}
[[ $(uname -m) == arm64 ]] || { echo "Apple Silicon required"; exit 1; }
(( $(sw_vers -productVersion | cut -d. -f1) >= 27 )) || { echo "Для этой сборки нужна macOS 27+"; exit 1; }
[[ $(shasum -a 256 "$catalog" | cut -d' ' -f1) == "$pin" ]] || exit 1
clear_cache() {
  for i in {0..4}; do
    path="$cache/$(plutil -extract "files.$i.sha256" raw "$catalog")"
    for file in "$path" "$path.packed" "$path.packed.progress"; do
      if [[ -f "$file" ]]; then unlink "$file"; fi
    done
  done
}
transfer() { "$here/Fetch" "$1" "$catalog" "$pin" "$origin" "$cache"; }
case "$mode" in
  pause) transfer pause; exit ;;
  cancel)
    transfer cancel
    exec 9>"$work/installation.lock"
    lockf -t 5 9 || { echo "Распаковка уже началась. Дождитесь её завершения."; exit 1; }
    clear_cache
    exit 0 ;;
  plan) transfer estimate; exit ;;
  interactive|install) ;;
  *) exit 2 ;;
esac
check_new() {
  for path in "$profile" "$apps/Helm.app"; do
    if [[ -e "$path" || -L "$path" ]]; then echo "Already exists: $path"; exit 1; fi
  done
}
if [[ "$origin" == bundled ]]; then
  for component in desktop.zip engine.tgz linux.gz pi.tgz; do
    if [[ ! -f "$here/artifacts/$component" ]]; then
      echo "Не найден artifacts/$component. Нужен полный комплект Helm 0.1.0."
      echo "См. раздел «Установка» в README на https://github.com/d4niluck/helm"
      exit 1
    fi
  done
fi
mkdir -p "$apps" "$work"
exec 9>"$work/installation.lock"
lockf -t 0 9 || { echo "Установка уже запущена"; exit 1; }
stage="$work/unpacked"
app="$stage/Helm.app"
# A power loss can separate the two renames. Only finish our own marked transaction.
if [[ -f "$profile/.install-$pin" && -d "$app" && ! -e "$apps/Helm.app" && ! -L "$apps/Helm.app" ]]; then
  codesign --verify --deep --strict "$app"
  mv "$app" "$apps/Helm.app"
  unlink "$profile/.install-$pin"
  clear_cache
  echo "Готово: $apps/Helm.app"
  exit 0
fi
check_new
if [[ "$mode" == interactive ]]; then
  transfer estimate
  echo "Установка в $apps. Рекомендуется 64 ГиБ ОЗУ. Для паузы и отмены загрузки есть pause.command и cancel.command."
  read -r -p "Начать установку? [y/N] " answer
  [[ "$answer" == y ]] || exit 0
fi
[[ $(shasum -a 256 "$here/unpack.mjs" | cut -d' ' -f1) == '38d10331aa77b86b4181526826454c789261c3657698ae12ab61d4ed2da4c002' ]] || exit 1
if [[ -f "$work/staging" && -d "$stage" ]]; then rm -rf -- "$stage"; fi
transfer install
mkdir "$stage"
touch "$work/staging"
trap 'if [[ ! -f "$profile/.install-$pin" ]]; then rm -rf -- "$stage"; fi' EXIT
artifact() {
  [[ $(plutil -extract "files.$1.name" raw "$catalog") == "$2" ]] || exit 1
  echo "$cache/$(plutil -extract "files.$1.sha256" raw "$catalog")"
}
echo "Распаковка Helm и Linux"
ditto -x -k "$(artifact 0 desktop.zip)" "$stage"
app="$stage/Helm.app"
codesign --verify --deep --strict "$app"
[[ $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") == local.helm.desktop ]]
data="$stage/Helm"
mkdir -p "$data/gui"
tar -xzf "$(artifact 1 pi.tgz)" -C "$data"
tar -xzf "$(artifact 2 engine.tgz)" -C "$data"
"$app/Contents/MacOS/node" "$here/unpack.mjs" "$(artifact 3 linux.gz)" "$(artifact 4 model.safetensors).packed" "$data"
"$app/Contents/Resources/disk-tools/e2fsck" -fn "$data/alpine-dev-v2.ext4"
check_new
touch "$data/.install-$pin"
mv "$data" "$profile"
mv "$app" "$apps/Helm.app"
unlink "$profile/.install-$pin"
clear_cache
echo "Готово: $apps/Helm.app"
