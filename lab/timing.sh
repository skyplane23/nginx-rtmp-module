#!/bin/bash
# Run only inside the disposable lab container. No host ports or live streams.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p /tmp/hls/dynamic
chown -R www-data:www-data /tmp/hls
sed -e 's/fragment 1s/fragment 5s/g;s/length 8s/length 60s/g;s/timeout 3s/timeout 15s/g' \
    -e 's|error_log stderr warn|error_log /tmp/err.log warn|' nginx.conf >/tmp/lab.conf
nginx=/usr/local/nginx/sbin/nginx
"$nginx" -c /tmp/lab.conf
trap '"$nginx" -s stop -c /tmp/lab.conf' EXIT
root=/tmp/hls/dynamic

field() {
    sed -n "s/^#EXT-X-$2://p" "$root/$1/index.m3u8"
}

wait_playlist() {
    local file="$root/$1/index.m3u8" i
    for i in {1..100}; do
        if [[ -s "$file" ]] && [[ $(field "$1" MEDIA-SEQUENCE) == "$2" ]]; then
            return
        fi
        sleep .03
    done
    echo "Unexpected final playlist for $1 (expected sequence $2)" >&2
    exit 1
}

# Both tracks cross the 24-bit extension threshold and 2^25 ms in lockstep.
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=128x72:rate=60 \
    -an -t 12 -c:v libx264 -threads 2 -preset ultrafast -tune zerolatency \
    -g 60 -sc_threshold 0 -f flv /tmp/video.flv
for start in 0 16772000 33549000; do
    perl timing-publisher.pl "sync${start}_low" "$start" 0 </tmp/video.flv
    dir="$root/sync${start}_low"
    echo "start=$start ms, segments=$(find "$dir" -name '*.ts' | wc -l)"
    grep -E '^#EXTINF' "$dir/index.m3u8"
    [[ $(grep -c '^#EXTINF:5\.000,' "$dir/index.m3u8") == 2 ]]
    [[ $(find "$dir" -name '*.ts' | wc -l) == 3 ]]
done
if grep -q 'force fragment split' /tmp/err.log; then exit 1; fi
echo 'PASS synchronized controls'

# Simulate a 2 * 2^24 ms gap between tracks. Only the metadata clock is ahead.
ffmpeg -nostdin -loglevel error -i /tmp/video.flv -c copy -f flv \
    rtmp://127.0.0.1:1935/dynamic/skew_high
sleep .2
grep -q '^#EXTINF:5\.000,' "$root/skew_high/index.m3u8"
perl timing-publisher.pl skew_low 0 33554432 </tmp/video.flv
splits=$(grep -c 'force fragment split' /tmp/err.log || true)
tiny=$(find "$root/skew_low" -name '*.ts' -size 376c | wc -l)
echo "12 seconds, offset=33554432 ms, forced splits=$splits, 376-byte files=$tiny"
head -4 /tmp/err.log
head -10 "$root/skew_low/index.m3u8"
cat "$root/skew.m3u8"
(( splits > 1050 && splits < 1200 && tiny > 0 ))
grep -q '^#EXTINF:0\.000,' "$root/skew_low/index.m3u8"
grep -q 'skew_low/index.m3u8' "$root/skew.m3u8"
grep -q 'skew_high/index.m3u8' "$root/skew.m3u8"
echo 'REPRODUCED forced splits and advertisement of damaged variant'

# Same video clock and starting point, independent keyframe schedules.
variant() {
    local name=$1 gop=$2
    ffmpeg -nostdin -loglevel error -f lavfi -i color=size=128x72:rate=60000/1001 \
        -an -t 306 -c:v libx264 -threads 1 -preset ultrafast -tune zerolatency \
        -g "$gop" -sc_threshold 0 -f flv "rtmp://127.0.0.1:1935/dynamic/$name"
    local pl="$root/$name/index.m3u8"
    # 306 s at 60000/1001 fps, 12 entries retained, including the final partial.
    if [[ $gop == 105 ]]; then wait_playlist "$name" 47; else wait_playlist "$name" 39; fi
    echo "$name GOP=$gop"
    head -7 "$pl"
}
variant aligned_low 120
variant aligned_high 120
variant separate_low 105
variant separate_high 120
for pair in aligned separate; do
    cat "$root/$pair.m3u8"
    grep -q "${pair}_low/index.m3u8" "$root/$pair.m3u8"
    grep -q "${pair}_high/index.m3u8" "$root/$pair.m3u8"
done
[[ $(field aligned_low MEDIA-SEQUENCE) == "$(field aligned_high MEDIA-SEQUENCE)" ]]
[[ $(field aligned_low TARGETDURATION) == "$(field aligned_high TARGETDURATION)" ]]
[[ $(field separate_low MEDIA-SEQUENCE) -gt $(field separate_high MEDIA-SEQUENCE) ]]
[[ $(field separate_low TARGETDURATION) == 5 && $(field separate_high TARGETDURATION) == 6 ]]
echo 'REPRODUCED divergent playlist timelines with independent GOPs'
