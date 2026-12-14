#!/bin/bash
set -euo pipefail

nginx=/usr/local/nginx/sbin/nginx
base=http://127.0.0.1:8080
root=/tmp/hls
mkdir -p "$root"/{original,dynamic,flat}
chown -R www-data:www-data "$root"
sed 's/hls_variant_timeout 3s/hls_variant_timeout 0s/g' /lab/nginx.conf >/tmp/invalid.conf
if "$nginx" -t -c /tmp/invalid.conf 2>/tmp/invalid.log; then
    echo "Expected zero timeout to be rejected" >&2
    exit 1
fi
grep -q 'hls_variant_timeout must be positive' /tmp/invalid.log
"$nginx" -t -c /lab/nginx.conf
"$nginx" -c /lab/nginx.conf
trap 'jobs -p | xargs -r kill -KILL 2>/dev/null || true; "$nginx" -s stop -c /lab/nginx.conf' EXIT

publish() {
    local size=1280x720
    if [[ $1 == *_low ]]; then size=960x540; fi
    ffmpeg -nostdin -loglevel error -re -f lavfi -i "testsrc2=size=$size:rate=10" \
        -c:v libx264 -threads 2 -preset ultrafast -tune zerolatency -g 10 -sc_threshold 0 \
        -f flv "rtmp://127.0.0.1:1935/$1" &
    publisher=$!
}

stop() {
    kill -TERM "$1"
    wait "$1" || [[ $? == 255 ]]
}

status() {
    curl --max-time 2 -s -o /dev/null -w '%{http_code}' "$base/$1"
}

expect() {
    local master=$1 expected=$2 actual='' body='' i
    for i in {1..70}; do
        body=$(curl -fs --max-time 2 "$base/$master.m3u8" || true)
        actual=$(printf '%s\n' "$body" | awk '/^[^#]/ {print}' | paste -sd, -)
        if [[ $actual == "$expected" && $body == '#EXTM3U'* ]]; then
            echo "PASS $master -> $actual"
            return
        fi
        sleep 0.15
    done
    echo "FAIL $master expected $expected, got $body" >&2
    find "$root" -name '*.m3u8' -print -exec cat {} \; >&2
    exit 1
}

check_video() {
    local path=$1 expected=$2 playlist segment size
    playlist=$(curl -fsS "$base/$path")
    segment=$(echo "$playlist" | awk '/\.ts$/ {last=$0} END {print last}')
    [[ -n "$segment" ]]
    size=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of csv=p=0:s=x "$base/$(dirname "$path")/$segment" | sed -n '1p')
    [[ $size == "$expected" ]] || { echo "Expected $expected, got $size"; exit 1; }
    echo "PASS $path -> $segment ($size)"
}

high=devils_high/index.m3u8
low=devils_low/index.m3u8
publish original/devils_high
control=$publisher
publish dynamic/devils_high
hd=$publisher
expect original/devils "$low,$high"
[[ $(status "original/$low") == 404 ]]
echo 'PASS reproduced dangling 540p link in the original master'
stop "$control"
expect dynamic/devils "$high"
check_video "dynamic/$high" 1280x720
timeout 12 ffmpeg -nostdin -loglevel error -xerror -i "$base/dynamic/devils.m3u8" \
    -frames:v 5 -f null -
echo 'PASS decoded five frames via the 720p-only master'

# A recently touched playlist without its segment must not be advertised.
mkdir -p "$root/dynamic/devils_low"
chown www-data:www-data "$root/dynamic/devils_low"
printf '#EXTM3U\n#EXTINF:1.0,\n999999.ts\n' >"$root/dynamic/$low"
master="$root/dynamic/devils.m3u8"
before=$(stat -c %y "$master")
for i in {1..20}; do
    [[ $(stat -c %y "$master") != "$before" ]] && break
    sleep 0.1
done
[[ $(stat -c %y "$master") != "$before" ]]
[[ $(curl -fsS "$base/dynamic/devils.m3u8" | grep -v '^#') == "$high" ]]
echo 'PASS excluded fresh playlist referencing a missing segment'
rm "$root/dynamic/$low"

publish dynamic/devils_low
sd=$publisher
expect dynamic/devils "$low,$high"
check_video "dynamic/$low" 960x540
publish dynamic/football1_high
football=$publisher
expect dynamic/football1 football1_high/index.m3u8
expect dynamic/devils "$low,$high"
stop "$football"
kill -STOP "$sd"
expect dynamic/devils "$high"
[[ -f "$root/dynamic/$low" ]]
echo 'PASS stalled 540p excluded while its playlist still exists'
kill -CONT "$sd"
expect dynamic/devils "$low,$high"
stop "$hd"
expect dynamic/devils "$low"
check_video "dynamic/$low" 960x540
publish dynamic/devils_high
hd=$publisher
expect dynamic/devils "$low,$high"
stop "$sd"
expect dynamic/devils "$high"
stop "$hd"

publish flat/football1_high
flat=$publisher
expect flat/football1 football1_high.m3u8
publish flat/football1_low
flatlow=$publisher
expect flat/football1 football1_low.m3u8,football1_high.m3u8
check_video flat/football1_high.m3u8 1280x720
stop "$flatlow"
stop "$flat"

for i in {1..30}; do
    if [[ $(status dynamic/devils.m3u8) == 404 ]]; then
        echo 'PASS default HLS cleanup removed the idle master (HTTP 404)'
        exit 0
    fi
    sleep 1
done
echo 'FAIL master survived HLS cleanup' >&2
exit 1
