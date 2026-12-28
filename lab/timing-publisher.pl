#!/usr/bin/perl
# Lab-only RTMP publisher. Input: video-only FLV on stdin. The second clock
# uses header-only AAC timing markers (no encoded audio or audio samples).
use strict;
use warnings;
use IO::Socket::INET;

my ($name, $start, $offset) = @ARGV;
die "usage: $0 NAME START_MS CLOCK_OFFSET_MS\n"
    unless @ARGV == 3 && $name =~ /^\w+$/ && $start =~ /^\d+$/ && $offset =~ /^\d+$/;
alarm 30;
my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => 1935,
                                   Proto => 'tcp', Timeout => 5) or die $!;
$socket->autoflush(1);
sub take {
    my ($fh, $n) = @_;
    my $b = '';
    while (length($b) < $n) {
        my $r = read($fh, $b, $n-length($b), length($b));
        die "short input\n" unless $r;
    }
    return $b;
}
sub u24 { return substr(pack('N', $_[0]), 1) }
sub amfstr { return pack('Cn', 2, length($_[0])) . $_[0] }
sub number { return pack('Cd>', 0, $_[0]) }
my (%prev, %count);
my $max_fmt = $ENV{FMT} // 0;
sub clock_ms {
    my $ms = shift;
    return $start + $ms + ($ms >= ($ENV{JUMP_AT} // 1e10) ? 16777216 : 0);
}
sub send_msg {
    my ($csid, $type, $stream, $ts, $data) = @_;
    my $old = $prev{$csid};
    my ($fmt, $time) = (0, $ts);
    if ($max_fmt && $old && $type <= 9 && $ts >= $old->{ts}) {
        $time = $ts - $old->{ts};
        $fmt = 1;
        if ($max_fmt >= 2 && length($data) == $old->{len} && $type == $old->{type}) {
            $fmt = 2;
            $fmt = 3 if $max_fmt == 3 && $old->{fmt} && $time == $old->{time};
        }
    }
    $prev{$csid} = {ts=>$ts, time=>$time, fmt=>$fmt, len=>length($data), type=>$type};
    my $extended = $time >= 0xffffff ? pack('N', $time) : '';
    $count{"fmt$fmt" . ($extended ? '_ext' : '')}++;
    my $header = chr(($fmt << 6) | $csid);
    $header .= u24($extended ? 0xffffff : $time) if $fmt < 3;
    $header .= u24(length($data)) . chr($type) if $fmt < 2;
    $header .= pack('V', $stream) if $fmt == 0;
    while (length($data)) {
        print {$socket} $header, $extended, substr($data, 0, 128, '') or die $!;
        $header = chr(0xc0 | $csid);
    }
}
print {$socket} "\x03", "\0" x 1536;
my $hello = take($socket, 3073);
print {$socket} substr($hello, 1, 1536);
send_msg(3, 20, 0, 0, amfstr('connect') . number(1) . "\x03\x00\x03app" .
         amfstr($ENV{APP} // 'dynamic') . "\0\0\x09");
send_msg(3, 20, 0, 0, amfstr('createStream') . number(2) . "\x05");
send_msg(5, 20, 1, 0, amfstr('publish') . number(0) . "\x05" .
         amfstr($name) . amfstr('live'));
send_msg(4, 8, 1, 0, "\xaf\x00\x11\x90") unless $ENV{VIDEO_ONLY};
die "FLV required" unless substr(take(*STDIN, 13), 0, 3) eq 'FLV';
my $ticks = 0;
# Reproduce a live relay that delivers AAC before the AVC sequence header.
# Continue at the next tick in the normal loop, without duplicate markers.
while ($ticks < ($ENV{AUDIO_LEAD_TICKS} // 0)) {
    send_msg(4, 8, 1, clock_ms(int($ticks * 1024 / 48)) + $offset, "\xaf\x01");
    $ticks++;
}
while (!eof(STDIN)) {
    my $h = take(*STDIN, 11);
    my $len = unpack('N', "\x00" . substr($h, 1, 3));
    my $ms = unpack('N', substr($h, 7, 1) . substr($h, 4, 3));
    my $payload = take(*STDIN, $len);
    take(*STDIN, 4);
    next unless ord($h) == 9;
    if (!$ENV{VIDEO_ONLY} && ord(substr($payload, 1, 1)) == 1) {
        while (int($ticks * 1024 / 48) <= $ms) {
            my $t = int($ticks * 1024 / 48);
            my $skew = $t >= ($ENV{SKEW_FROM} // 0) && $t < ($ENV{SKEW_UNTIL} // 1e10);
            my $delta = $ENV{AUDIO_BEHIND} ? -$offset : $offset;
            send_msg(4, 8, 1, clock_ms($t) + ($skew ? $delta : 0), "\xaf\x01");
            $ticks++;
        }
    }
    send_msg(6, 9, 1, clock_ms($ms), $payload) unless $ENV{AUDIO_ONLY};
}
send_msg(4, 8, 1, $start + $ENV{TAIL_MS}, "\xaf\x01") if defined $ENV{TAIL_MS};
print "$_=$count{$_} " for sort keys %count;
print "\n";
send_msg(5, 20, 1, 0, amfstr('closeStream') . number(0) . "\x05") if $ENV{CLOSE_STREAM};
shutdown($socket, 1);
1 while read($socket, my $discard, 4096);
