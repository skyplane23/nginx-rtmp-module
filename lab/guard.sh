#!/bin/bash
# Run in a disposable lab container with lab/ mounted at /cases (read only).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p /tmp/hls/{dynamic,original,flat}
chown -R www-data:www-data /tmp/hls
sed -e 's/fragment 1s/fragment 5s/g;s/length 8s/length 60s/g;s/timeout 3s/timeout 15s/g' \
    -e 's|error_log stderr warn|error_log /tmp/err.log warn|' \
    -e '/application dynamic {/a hls_diagnostics on; hls_fragment_guard on; hls_variant_health on;' \
    -e '/application flat {/a hls_diagnostics on; hls_variant_health on;' nginx.conf >/tmp/lab.conf
nginx=/usr/local/nginx/sbin/nginx
sed 's/hls_variant_dynamic on;/hls_variant_dynamic off;/' /tmp/lab.conf >/tmp/invalid.conf
if "$nginx" -t -c /tmp/invalid.conf 2>/tmp/invalid.log; then exit 1; fi
grep -q 'hls_variant_health requires hls_variant_dynamic on' /tmp/invalid.log
"$nginx" -c /tmp/lab.conf
trap '"$nginx" -s stop -c /tmp/lab.conf' EXIT
root=/tmp/hls/dynamic
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=128x72:rate=60 \
    -an -t 12 -c:v libx264 -threads 2 -preset ultrafast -tune zerolatency \
    -g 60 -sc_threshold 0 -f flv /tmp/video.flv
publish() {
    perl timing-publisher.pl "$1" "${2:-0}" "${3:-0}" </tmp/video.flv
}

trap 'echo "Failed at line $LINENO" >&2; tail -10 /tmp/err.log >&2' ERR
check_video() {
    local file=$1 flags
    flags=$(ffprobe -v quiet -select_streams v:0 -show_entries packet=flags \
        -of csv=p=0 "$file" | sed -n '1p')
    [[ $flags == K* ]]
    ffmpeg -nostdin -loglevel quiet -xerror -i "$file" -map 0:v:0 -an -frames:v 5 -f null -
}

# Independent of guard. An audio timestamp just 10ms before the last cut used
# to produce TARGETDURATION=204963823041217 on this input.
ffmpeg -nostdin -loglevel error -i /tmp/video.flv -c copy -t 5.01 /tmp/short.flv
TAIL_MS=4990 APP=original perl timing-publisher.pl late_low 0 0 </tmp/short.flv
grep -qx '#EXT-X-TARGETDURATION:5' /tmp/hls/original/late_low/index.m3u8
CLOSE_STREAM=1 TAIL_MS=4990 perl timing-publisher.pl late_low 0 0 </tmp/short.flv
[[ $(grep -c 'event=summary' /tmp/err.log) == 1 ]]
[[ $(grep -c '^#EXTINF:' "$root/late_low/index.m3u8") == 1 ]]
grep -qx '#EXTINF:5.000,' "$root/late_low/index.m3u8"
[[ ! -e "$root/late_low/1.ts" ]]
echo 'PASS late packet and dropping zero-duration tail'

# AAC can arrive ahead of the next keyframe. The declared length and the
# decision to cut must use video time, even with all guard options disabled.
for app in original dynamic; do
    APP=$app publish ahead_low 12000000 200
    dir=/tmp/hls/$app/ahead_low
    [[ $(grep -c '^#EXTINF:5.000,' "$dir/index.m3u8") == 2 ]]
    for i in 0 1 2; do
        ffprobe -v quiet -select_streams v:0 -show_entries packet=dts_time \
            -of csv=p=0 "$dir/$i.ts" | sed -n '1p'
    done | awk -F, 'NR > 1 && ($1 - last != 5) {exit 1} {last=$1} END {if (NR != 3) exit 1}'
done
# A keyframe at 4.9 s must not become eligible because AAC passed 5 s.
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=128x72:rate=60 \
    -an -t 12 -c:v libx264 -threads 2 -preset ultrafast -tune zerolatency \
    -g 294 -sc_threshold 0 -f flv /tmp/early.flv
perl timing-publisher.pl early_low 12000000 200 </tmp/early.flv
grep -qx '#EXTINF:9.800,' "$root/early_low/index.m3u8"
[[ $(grep -c '^#EXTINF:' "$root/early_low/index.m3u8") == 2 ]]
echo 'PASS AAC ahead: EXTINF matches keyframes and early keyframes do not cut'

# Flat app: diagnostic mode and health filtering, no guard. The storm still
# occurs. Check totals, bounded output and both health criteria independently.
flat=/tmp/hls/flat
APP=flat publish bad_high
APP=flat publish bad_low 0 33554432
[[ $(grep -c 'event=timestamp_jump' /tmp/err.log) == 1 ]]
grep -Eq 'event=summary .* forced=1122 .* sequence=1123$' /tmp/err.log
[[ $(find "$flat" -name 'bad_low-*.ts' -size 376c | wc -l) == 561 ]]
[[ $(grep '^bad_' "$flat/bad.m3u8") == bad_high.m3u8 ]]
for mode in tiny zero; do
    APP=flat publish "${mode}_low"
    grep -qx "${mode}_low.m3u8" "$flat/$mode.m3u8"
    if [[ $mode == tiny ]]; then
        truncate -s 376 "$flat/${mode}_low-2.ts"
    else
        sed -i 's/^#EXTINF:.*/#EXTINF:0.000,/' "$flat/${mode}_low.m3u8"
    fi
    APP=flat publish "${mode}_high"
    [[ $(grep "^${mode}_" "$flat/$mode.m3u8") == "${mode}_high.m3u8" ]]
done
echo 'PASS diagnostics: 1122 forced cuts, 561 tiny files, one jump warning plus summary'
echo 'PASS health rejects zero duration and header-only TS independently'

publish skew_high
publish skew_low 0 33554432
[[ ! -e "$root/skew_low/index.m3u8" ]]
[[ $(grep '^skew_' "$root/skew.m3u8") == skew_high/index.m3u8 ]]
grep -Eq 'event=summary .* forced=0 .* suspended=1 resumed=0 sequence=0$' /tmp/err.log
echo 'PASS guard at startup: no LOW published, HIGH stays available'
publish skew_low
publish skew_low 0 33554432
[[ $(grep '^skew_' "$root/skew.m3u8") == skew_high/index.m3u8 ]]
grep -qx '# suspended' "$root/skew_low/index.m3u8"
echo 'PASS restored window is also withdrawn on a bad restart'

# US West: AAC arrives before the AVC config. Five ticks give 0.085 s
# with only PAT/PMT; 24 ticks flush some AAC before the first video packet.
for ticks in 5 24; do
    pair=lead$ticks
    low=${pair}_low
    # Same arrival order with synchronized clocks must keep HIGH playable.
    AUDIO_LEAD_TICKS=$ticks publish "${pair}_high" 12000000 0
    check_video "$root/${pair}_high/0.ts"
    AUDIO_LEAD_TICKS=$ticks publish "$low" 12000000 50331648
    [[ ! -e "$root/$low/index.m3u8" ]]
    [[ -z $(find "$root/$low" -name '*.ts' -print -quit) ]]
    [[ $(grep "^$pair" "$root/$pair.m3u8") == "${pair}_high/index.m3u8" ]]
    tail -1 /tmp/err.log | grep -Eq 'forced=1 empty=1 .* suspended=1 resumed=0 sequence=0$'

    # A rejected opening must not consume id 0, even on in-session recovery.
    AUDIO_LEAD_TICKS=$ticks SKEW_UNTIL=4500 publish "$low" 12000000 50331648
    grep -qx '0.ts' "$root/$low/index.m3u8"
    grep -qx "$low/index.m3u8" "$root/$pair.m3u8"
    check_video "$root/$low/0.ts"

    # On a restart mark the previous window suspended without appending a
    # broken tail. Another worker must not advertise it on a HIGH rewrite.
    cp "$root/$low/index.m3u8" /tmp/before.m3u8
    AUDIO_LEAD_TICKS=$ticks publish "$low" 12000000 50331648
    grep -qx '# suspended' "$root/$low/index.m3u8"
    sed '$d' "$root/$low/index.m3u8" | cmp /tmp/before.m3u8 -
    [[ ! -e "$root/$low/2.ts" ]]
    [[ $(grep "^$pair" "$root/$pair.m3u8") == "${pair}_high/index.m3u8" ]]
    publish "${pair}_high"
    [[ $(grep "^$pair" "$root/$pair.m3u8") == "${pair}_high/index.m3u8" ]]
    publish "$low"
    check_video "$root/$low/2.ts"
    grep -qx "$low/index.m3u8" "$root/$pair.m3u8"
    echo "PASS AAC lead ($ticks ticks): no residual, recovery and continuous restart"
done

publish pair_high
SKEW_FROM=6500 publish pair_low 0 33554432
grep -qx '# suspended' "$root/pair_low/index.m3u8"
[[ $(grep -c '^#EXTINF:' "$root/pair_low/index.m3u8") == 2 ]]
[[ $(grep '^pair_' "$root/pair.m3u8") == pair_high/index.m3u8 ]]
publish pair_high
[[ $(grep '^pair_' "$root/pair.m3u8") == pair_high/index.m3u8 ]]
SKEW_FROM=6500 publish pair_high 0 33554432
[[ ! -e "$root/pair.m3u8" ]]
publish pair_low
[[ $(grep '^pair_' "$root/pair.m3u8") == pair_low/index.m3u8 ]]
echo 'PASS suspended peer stays excluded on rewrite, both fail, one restarts'

SKEW_FROM=2000 SKEW_UNTIL=4500 publish recover_low 0 33554432
grep -Eq 'event=resume .* track=video ts_ms=5000 ' /tmp/err.log
[[ $(grep -c '^#EXT-X-DISCONTINUITY$' "$root/recover_low/index.m3u8") == 2 ]]
grep -qx 'recover_low/index.m3u8' "$root/recover.m3u8"
check_video "$root/recover_low/1.ts"
echo 'PASS recovery on a decodable keyframe in same publication'
AUDIO_BEHIND=1 SKEW_FROM=2000 SKEW_UNTIL=4500 publish reverse_low 33554432 33554432
grep -Eq 'event=suspend .* track=audio .* skew_ms=-33554[0-9]{3}$' /tmp/err.log
cmp "$root/recover_low/index.m3u8" "$root/reverse_low/index.m3u8"
check_video "$root/reverse_low/1.ts"
echo 'PASS same behavior for the opposite clock offset'

for fmt in 0 1 2 3; do
    FMT=$fmt publish "cross${fmt}_low" 16772000
    cmp "$root/cross0_low/index.m3u8" "$root/cross${fmt}_low/index.m3u8"
    [[ $(grep -c '^#EXTINF:5.000,' "$root/cross${fmt}_low/index.m3u8") == 2 ]]
    stats=$(FMT=$fmt JUMP_AT=3000 publish "jump${fmt}_low")
    echo "max fmt=$fmt $stats"
    if (( fmt == 3 )); then
        [[ $stats == *fmt3=* && $stats == *fmt2_ext=* ]]
    else
        [[ $stats == *fmt${fmt}_ext=* ]]
    fi
    cmp "$root/jump0_low/index.m3u8" "$root/jump${fmt}_low/index.m3u8"
    [[ $(grep -c '^#EXT-X-DISCONTINUITY$' "$root/jump${fmt}_low/index.m3u8") == 2 ]]
    check_video "$root/jump${fmt}_low/1.ts"
done
VIDEO_ONLY=1 JUMP_AT=3000 publish video_low
AUDIO_ONLY=1 publish audio_low
[[ $(grep -c '^#EXT-X-DISCONTINUITY$' "$root/video_low/index.m3u8") == 2 ]]
[[ $(grep -c '^#EXTINF:' "$root/audio_low/index.m3u8") == 3 ]]
check_video "$root/video_low/1.ts"
echo 'PASS compressed headers, extended deltas, single jump and single-track inputs'

# A short audio-only input has the same 85 ms duration as the rejected
# fragment but must flush its pending AAC on a normal disconnect.
ffmpeg -nostdin -loglevel error -i /tmp/video.flv -c copy -t 0.11 /tmp/brief.flv
AUDIO_ONLY=1 perl timing-publisher.pl brief_low 0 0 </tmp/brief.flv
grep -qx '#EXTINF:0.085,' "$root/brief_low/index.m3u8"
[[ $(stat -c %s "$root/brief_low/0.ts") -gt 376 ]]
grep -qx 'brief_low/index.m3u8' "$root/brief.m3u8"
VIDEO_ONLY=1 perl timing-publisher.pl brief_high 0 0 </tmp/brief.flv
check_video "$root/brief_high/0.ts"
echo 'PASS short audio-only and video-only tails with media'

pids=()
for i in {1..6}; do
    publish "load${i}_high" >/dev/null &
    pids+=($!)
    SKEW_FROM=2000 SKEW_UNTIL=4500 publish "load${i}_low" 0 33554432 >/dev/null &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
for i in {1..6}; do
    [[ $(grep -c '^#EXT-X-STREAM-INF:' "$root/load$i.m3u8") == 2 ]]
    [[ $(grep -c '^#EXTINF:' "$root/load${i}_low/index.m3u8") == 3 ]]
done
[[ -z $(find "$root" -name '*.ts' -size -377c -print -quit) ]]
if grep -Erq '^#EXTINF:0\.000,' "$root" --include='*.m3u8'; then exit 1; fi
if grep -Eq '\[(alert|emerg|crit|error)\]|exited on signal|force fragment split' /tmp/err.log; then exit 1; fi
echo 'PASS 12 concurrent publishers, no empty fragments in guarded app'

# 19 minutes of media in accelerated time. Introduce the offset after a
# healthy first cut and check that the sequence freezes after closing the tail.
ffmpeg -nostdin -loglevel error -stream_loop 94 -i /tmp/video.flv -c copy -f flv /tmp/long.flv
SKEW_FROM=6500 perl timing-publisher.pl long_low 0 33554432 </tmp/long.flv
[[ $(find "$root/long_low" -name '*.ts' | wc -l) == 2 ]]
[[ -z $(find "$root/long_low" -name '*.ts' -size -377c -print -quit) ]]
[[ ! -e "$root/long.m3u8" ]]
tail -1 /tmp/err.log
tail -1 /tmp/err.log | grep -Eq 'event=summary .* forced=1 empty=0 skipped=[1-9][0-9]{5,} suspended=1 resumed=0 sequence=2$'
echo 'PASS sustained offset for 19 minutes of accelerated input'
