#!/bin/bash
# 試験が ~/Library/Preferences に残した使い捨ての設定（stacknest-test.*.plist）を名前で消す。
#
# cfprefsd は消した plist を後から書き戻すことがあるので（spec G71 §4.5）、新しく現れなくなるまで繰り返す:
# 間隔 2 s、10 s 続けて現れなければ終わり、上限 60 s。終わりに「消した数・残った数」を 1 行出し、
# 残りがあるか、上限に達した（書き戻しが収まらなかった）ときは終了コード 1。defaults や cfprefsd は呼ばない。手元で swift test / xcodebuild test の後に走らせる。
#
# 環境変数（試験のため）:
#   STACKNEST_PREFS_DIR       対象のフォルダ（既定 ~/Library/Preferences）
#   STACKNEST_SWEEP_INTERVAL  繰り返しの間隔の秒（既定 2）
#   STACKNEST_SWEEP_QUIET     この秒数続けて現れなければ終わる（既定 10）
#   STACKNEST_SWEEP_LIMIT     全体の上限の秒（既定 60）
set -euo pipefail
shopt -s nullglob

dir="${STACKNEST_PREFS_DIR:-$HOME/Library/Preferences}"
interval="${STACKNEST_SWEEP_INTERVAL:-2}"
quiet="${STACKNEST_SWEEP_QUIET:-10}"
limit="${STACKNEST_SWEEP_LIMIT:-60}"

if [ ! -d "$dir" ]; then
    echo "sweep-test-defaults: no such folder: $dir" >&2
    exit 2
fi

# Seconds since the epoch with sub-second precision (bash 3.2 has no EPOCHREALTIME).
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
# Exit status 0 when $1 >= $2 (decimal seconds).
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }
elapsed() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f\n", a - b }'; }

deleted=0
settled=0
start=$(now)
last_seen=$start
chunk=500
while :; do
    # One rm per chunk and one time reading per pass: a process start costs ~65 ms here, so per-file
    # spawns ran a few hundred files into the limit. Guard the expansions: bash 3.2 + set -u fails on "${a[@]}" when empty.
    files=("$dir"/stacknest-test.*.plist)
    n=${#files[@]}
    if [ "$n" -gt 0 ]; then
        i=0
        while [ "$i" -lt "$n" ]; do
            rm -f -- "${files[@]:i:chunk}" || true
            i=$((i + chunk))
        done
        for f in "${files[@]}"; do
            [ -e "$f" ] || deleted=$((deleted + 1))
        done
    fi
    t=$(now)
    if [ "$n" -gt 0 ]; then last_seen=$t; fi
    if ge "$(elapsed "$t" "$last_seen")" "$quiet"; then settled=1; break; fi
    if ge "$(elapsed "$t" "$start")" "$limit"; then break; fi
    sleep "$interval"
done

remaining=0
for f in "$dir"/stacknest-test.*.plist; do
    remaining=$((remaining + 1))
done
if [ "$settled" -eq 1 ]; then
    echo "sweep-test-defaults: deleted $deleted, remaining $remaining ($dir)"
else
    # Reached the limit while copies were still appearing; an empty folder at this instant proves nothing.
    echo "sweep-test-defaults: deleted $deleted, remaining $remaining, not settled after ${limit}s ($dir)"
fi
[ "$settled" -eq 1 ] && [ "$remaining" -eq 0 ]
