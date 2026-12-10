#!/bin/sh
# Every PC check: unit tests, watchdog test, compile check of every .lua.
# Run from the plugin folder:  sh tests/check_all.sh
set -e
cd "$(dirname "$0")"
luajit test_logic.lua
luajit test_plugin.lua
sh test_watchdog.sh
cd ..
n=0
for f in *.lua tests/*.lua; do luajit -b "$f" /dev/null; n=$((n+1)); done
echo "compiled $n files"
