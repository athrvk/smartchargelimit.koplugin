#!/bin/sh
# Every PC check: unit tests, watchdog test, compile check of every .lua.
# Run from the plugin folder:  sh tests/check_all.sh
set -e
cd "$(dirname "$0")"
luajit test_logic.lua
luajit test_plugin.lua
sh test_watchdog.sh
WDSH="busybox ash" sh test_watchdog.sh
cd ..
n=0
for f in *.lua tests/*.lua; do luajit -b "$f" /dev/null; n=$((n+1)); done
echo "compiled $n files"
# No accidental globals: only these may be read or written as globals.
ok="_G G_reader_settings io ipairs math next os pairs pcall print require table tonumber tostring type error setmetatable string dofile assert"
for f in *.lua; do
  for g in $(luajit -bl "$f" | grep -o 'G[GS]ET.*"[^"]*"' | grep -o '"[^"]*"' | tr -d '"' | sort -u); do
    case " $ok " in *" $g "*) ;; *) echo "unexpected global '$g' in $f"; exit 1 ;; esac
  done
done
echo "globals ok"
