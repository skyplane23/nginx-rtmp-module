#!/bin/bash
# Compare the same encodes and a single independent restart on both slicers.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p /tmp/hls/{dynamic,original}
chown -R www-data:www-data /tmp/hls
sed -e 's/fragment 1s/fragment 5s/g;s/length 8s/length 60s/g;s/timeout 3s/timeout 15s/g' \
    -e '/hls on;/a hls_continuous on; hls_diagnostics on; hls_fragment_guard on;' \
    -e '/application dynamic {/a hls_fragment_slicing aligned; hls_variant_health on;' \
    nginx.conf >/tmp/lab.conf
nginx=/usr/local/nginx/sbin/nginx
"$nginx" -c /tmp/lab.conf
trap '"$nginx" -s stop -c /tmp/lab.conf' EXIT
for gop in 105 120; do
    ffmpeg -nostdin -loglevel error -f lavfi -i color=size=128x72:rate=60000/1001 \
        -an -t 306 -c:v libx264 -threads 1 -preset ultrafast -tune zerolatency \
        -g "$gop" -sc_threshold 0 -f flv "/tmp/$gop.flv"
done
ffmpeg -nostdin -loglevel error -i /tmp/120.flv -c copy -t 153 /tmp/half.flv

send_video() {
    APP=$app VIDEO_ONLY=1 perl timing-publisher.pl "$1" 0 0 <"/tmp/$2.flv" >/dev/null
}
sequence() {
    sed -n 's/^#EXT-X-MEDIA-SEQUENCE://p' "$root/$1/index.m3u8"
}
for app in original dynamic; do
    root=/tmp/hls/$app
    send_video equal_low 120
    send_video equal_high 120
    send_video mixed_low 105
    send_video mixed_high 120
    send_video restart_low half
    send_video restart_low half
    send_video restart_high 120
    for name in equal_low equal_high mixed_low mixed_high restart_low restart_high; do
        pl=$root/$name/index.m3u8
        [[ $(grep -c '^#EXTINF:' "$pl") == 12 ]]
        echo "$app $name seq=$(sequence "$name") target=$(sed -n 's/^#EXT-X-TARGETDURATION://p' "$pl") durations=$(sed -n 's/^#EXTINF:\(.*\),/\1/p' "$pl" | sort -u | xargs)"
    done
    cmp "$root/equal_low/index.m3u8" "$root/equal_high/index.m3u8"
    if [[ $app == original ]]; then
        [[ $(sequence mixed_low) == 47 && $(sequence mixed_high) == 39 ]]
        [[ $(sequence restart_low) == 40 && $(sequence restart_high) == 39 ]]
    else
        [[ $(sequence mixed_low) == 48 && $(sequence mixed_high) == 48 ]]
        [[ $(sequence restart_low) == 48 && $(sequence restart_high) == 48 ]]
        grep -qx '#EXT-X-TARGETDURATION:5' "$root/mixed_low/index.m3u8"
        grep -qx '#EXT-X-TARGETDURATION:6' "$root/mixed_high/index.m3u8"
    fi
done
echo 'PASS matched GOPs, mixed GOPs and a separate restart'
