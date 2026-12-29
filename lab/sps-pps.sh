#!/bin/bash
# Run only inside the disposable Linux lab container with --network none.
set -euo pipefail
cd "$(dirname "$0")"
mode=${1:---baseline}
[[ $mode == --check || $mode == --baseline ]] || exit 2
mkdir -p /tmp/hls/{dynamic,original}
chown -R www-data:www-data /tmp/hls
if [[ $mode == --baseline ]]; then
    cp nginx.conf /tmp/lab.conf
else
    sed '/application dynamic {/a hls_inband_sps_pps on; hls_fragment_guard on; hls_variant_health on;' \
        nginx.conf >/tmp/lab.conf
fi
nginx=/usr/local/nginx/sbin/nginx
"$nginx" -t -c /tmp/lab.conf
"$nginx" -c /tmp/lab.conf
trap '"$nginx" -s stop -c /tmp/lab.conf' EXIT

encode() {
    ffmpeg -nostdin -loglevel error -f lavfi -i "testsrc2=size=$2:rate=30" -an \
        -t "$3" -c:v libx264 -pix_fmt yuv420p -profile:v "$4" -threads 1 \
        -preset veryfast -tune zerolatency -g 30 -sc_threshold 0 \
        -x264-params "repeat-headers=0:slices=2:sps-id=${5:-0}" -f flv "/tmp/$1.flv"
}
encode stale 128x72 1 baseline
encode current 256x144 4 high
encode fresh 192x96 2 main
encode alternate 192x96 1 main 7
publish() {
    APP="$1" VIDEO_ONLY=1 perl timing-publisher.pl "${2}_high" 0 0 <"/tmp/$3.flv" >/dev/null
}
# A zero exit status alone is insufficient. Verify decoded frame count and
# exact pixels of every standalone segment against a clean AVC sequence.
digest() {
    local file=$1 progress=/tmp/count
    : >"$progress"
    ffmpeg -nostdin -loglevel quiet -xerror -threads 1 -filter_threads 1 -i "$file" \
        -map 0:v:0 -an -fps_mode passthrough -progress "$progress" -f hash - || return 1
    grep -qx 'frame=30' "$progress"
}
declare -a good fresh
for clip in current fresh; do
    publish original "$clip" "$clip"
    dir=/tmp/hls/original/${clip}_high
    for file in "$dir"/*.ts; do
        h=$(digest "$file")
        if [[ $clip == current ]]; then good+=("$h"); else fresh+=("$h"); fi
    done
done
[[ ${#good[@]} == 4 && ${#fresh[@]} == 2 ]]
echo 'PASS reference clips: 6 independently decodable TS files'
publish original alternate alternate
alternate=$(digest /tmp/hls/original/alternate_high/0.ts)

perl avc-fixture.pl every /tmp/stale.flv /tmp/current.flv >/tmp/stale-config.flv
publish original stale stale-config
[[ -s /tmp/hls/original/stale_high/0.ts ]]
if h=$(digest /tmp/hls/original/stale_high/0.ts) && [[ $h == "${good[0]}" ]]; then
    echo 'Stale configuration did not reproduce the original failure' >&2
    exit 1
fi
echo 'REPRODUCED stale AVC configuration overriding current SPS/PPS'

# With a matching header these exact packet layouts must work even before
# the fix. In --check mode the only change to the input is the stale header.
cases=(every once split chunk length two refresh repeat)
header=/tmp/current.flv
if [[ $mode == --check ]]; then
    header=/tmp/stale.flv
    cases+=(switch multi truncated partial badlength badsets pps)
fi
for k in "${cases[@]}"; do
    next=fresh
    if [[ $k == multi ]]; then next=alternate; fi
    perl avc-fixture.pl "$k" "$header" /tmp/current.flv "/tmp/$next.flv" >"/tmp/$k.flv"
done

# Use a small picture and bounded slices to fit each NAL in one length byte.
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=64x48:rate=30 -an \
    -t 4 -c:v libx264 -threads 1 -preset veryfast -tune zerolatency -crf 38 \
    -g 30 -sc_threshold 0 -x264-params repeat-headers=0:slice-max-size=160 \
    -bsf:v filter_units=remove_types=6 -f flv /tmp/small.flv
publish original small small
if [[ $mode == --baseline ]]; then header=/tmp/small.flv; fi
perl avc-fixture.pl one "$header" /tmp/small.flv >/tmp/one.flv
cases+=(one)

for k in current "${cases[@]}"; do
    publish dynamic "$k" "$k"
    dir=/tmp/hls/dynamic/${k}_high
    grep -qx "${k}_high/index.m3u8" "/tmp/hls/dynamic/$k.m3u8"
    [[ $(grep -c '^#EXTINF:' "$dir/index.m3u8") == 4 ]]
    for i in {0..3}; do
        ref=${good[$i]}
        if [[ $k == one ]]; then ref=$(digest "/tmp/hls/original/small_high/$i.ts"); fi
        if [[ $k == current ]]; then cmp "/tmp/hls/original/current_high/$i.ts" "$dir/$i.ts"; fi
        if [[ ( $k == refresh || $k == switch ) && $i -ge 2 ]]; then ref=${fresh[$((i-2))]}; fi
        if [[ $k == multi && $i == 2 ]]; then ref=$alternate; fi
        if ! h=$(digest "$dir/$i.ts") || [[ $h != "$ref" ]]; then
            echo "Unexpected video or frame count for $k/$i.ts" >&2
            exit 1
        fi
    done
    echo "PASS $k: 120 frames identical to clean input across four segments"
done
