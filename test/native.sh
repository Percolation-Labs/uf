#!/bin/sh
# Exercise an installed UF with a fresh driver cache and no Python or Node on PATH.
set -eu
uf_bin=$(command -v "${UF_BIN:-uf}")
tmp=$(mktemp -d)
cleanup() {
  # Only remove this test's private, generated project.
  if [ -d "$tmp" ]; then /usr/bin/find "$tmp" -depth -delete; fi
}
trap cleanup EXIT
mkdir "$tmp/bin"
for tool in opam sh env cc gcc clang ld ar as ranlib xcrun uname git make pkg-config sed grep awk tr cat head cut tail sort dirname basename protoc; do
  if path=$(command -v "$tool"); then ln -s "$path" "$tmp/bin/$tool"; fi
done
export PATH="$tmp/bin" XDG_CACHE_HOME="$tmp/cache"
cd "$tmp"
if command -v python || command -v python3 || command -v node; then exit 1; fi
opam exec -- sh -c 'if command -v python || command -v python3 || command -v node; then exit 1; fi'
"$uf_bin" init --orders orders
cd orders
"$uf_bin" build
UF_TOKEN=$("$uf_bin" token)
export UF_TOKEN
"$uf_bin" run preview --customer Sam --priority Urgent \
  --delivery '{"city":"Bath","postcode":"BA1"}' --items '[{"sku":"tea","quantity":3}]'
"$uf_bin" check
"$uf_bin" diff .uf/functions.json
