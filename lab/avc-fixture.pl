#!/usr/bin/perl
# Generate a video-only FLV for timing-publisher.pl from two short lab clips.
# The stale sequence header and current in-band NAL units come from different
# encoders, while every slice is kept byte-for-byte identical to its source.
use strict;
use warnings;
my ($mode, $before, $current, $refresh) = @ARGV;
die "usage: $0 MODE stale.flv current.flv [refresh.flv]\n"
    unless defined $current && $mode =~ /^(every|once|split|chunk|length|refresh|switch|multi|repeat|truncated|partial|badsets|badlength|one|two|pps)$/;

sub take {
    my ($fh, $n) = @_;
    my $b = '';
    read($fh, $b, $n) == $n or die "short FLV input\n";
    return $b;
}
sub clip {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "$path: $!";
    die "expected FLV" unless substr(take($fh, 13), 0, 3) eq 'FLV';
    my ($config, @frames);
    while (!eof($fh)) {
        my $h = take($fh, 11);
        my $d = take($fh, unpack('N', "\0" . substr($h, 1, 3)));
        take($fh, 4);
        next unless ord($h) == 9;
        my $ms = unpack('N', substr($h, 7, 1) . substr($h, 4, 3));
        my $type = ord(substr($d, 1, 1));
        $config = $d if $type == 0;
        push @frames, [$ms, $d] if $type == 1;
    }
    die "expected AVC, 4-byte NAL sizes" unless defined($config)
        && (ord($config) & 15) == 7 && (ord(substr($config, 9, 1)) & 3) == 3;
    return ($config, @frames);
}
sub tag {
    my ($ms, $d) = @_;
    my $ts = pack('N', $ms);
    print "\x09", substr(pack('N', length $d), 1), substr($ts, 1),
          substr($ts, 0, 1), "\0\0\0", $d, pack('N', length($d) + 11);
}
sub parameter_sets {
    my $avcc = substr($_[0], 10);
    my @sets;
    for my $type (7, 8) {
        my $count = ord(substr($avcc, 0, 1, '')) & ($type == 7 ? 31 : 255);
        die "missing NAL $type" unless $count;
        for (1 .. $count) {
            my $len = unpack('n', substr($avcc, 0, 2, ''));
            my $set = substr($avcc, 0, $len, '');
            die "invalid NAL" unless length($set) == $len && (ord($set) & 31) == $type;
            push @sets, pack('N', $len) . $set;
        }
    }
    return @sets;
}

my ($stale) = clip($before);
my ($config, @video) = clip($current);
my @sets = parameter_sets($config);
binmode STDOUT;
print "FLV\x01\x01", pack('NN', 9, 0);
my $width = $mode eq 'one' ? 1 : $mode eq 'two' ? 2 : 4;
substr($stale, 9, 1, chr(0xfc + $width - 1));
if ($mode eq 'pps') {
    # Keep the correct SPS but force a PPS-only in-band correction.
    my (undef, $old_pps) = parameter_sets($stale);
    die "expected a different PPS" if $old_pps eq $sets[1];
    $stale = substr($config, 0, 10) . "\xe1" . substr($sets[0], 2)
           . "\x01" . substr($old_pps, 2);
    shift @sets;
}
my $clean_start = $mode eq 'truncated' || $mode eq 'partial';
tag(0, $clean_start ? $config : $stale);
for my $f (@video) {
    my ($ms, $data) = @$f;
    last if ($mode eq 'refresh' || $mode eq 'switch' || $mode eq 'multi') && $ms >= 2000;
    tag($ms, $stale) if $mode eq 'repeat' && $ms == 2000;
    if ($mode eq 'truncated') {
        tag($ms, substr($config, 0, 8))  if $ms == 1000;
        tag($ms, substr($config, 0, 12)) if $ms == 2000;
        tag($ms, $config) if $ms == 3000;
    }
    if ($mode eq 'partial') {
        # Valid AVCCs containing a single type, using two-byte set lengths.
        die "expected one SPS and one PPS" unless @sets == 2;
        my $prefix = substr($config, 0, 10);
        tag($ms, $prefix . "\xe1" . substr($sets[0], 2) . "\x00") if $ms == 1000;
        tag($ms, $prefix . "\xe0\x01" . substr($sets[1], 2)) if $ms == 2000;
    }
    if ($mode eq 'badlength' && $ms == 2000) {
        # A truncated header claiming a different length size.
        tag($ms, substr($stale, 0, 9) . "\xfd" . substr($stale, 10, 2));
    }
    if ($mode eq 'badsets' && $ms == 1000) {
        for my $bad ("\x67", "\x67\x64", "\x67\x64\x00", "\x67\x64\x00\x1e", "\x68",
                     "\x68\xc0\x00\x00\x01\x80", "\x68" . ("\xff" x 4096)) {
            tag($ms, "\x27\x01\0\0\0" . pack('N', length $bad) . $bad);
        }
    }
    if (!$clean_start && ($ms == 0 || ($mode eq 'every' && (ord($data) >> 4) == 1))) {
        if ($mode eq 'split') {
            # SPS, PPS and the first VCL arrive as different RTMP messages.
            tag($ms, "\x27\x01\0\0\0" . $_) for @sets;
        } else {
            substr($data, 5, 0, join('', @sets));
            if ($mode eq 'chunk' || $mode eq 'length') {
                # Put the SPS body or its length across a 128-byte RTMP chunk boundary.
                my $filler = "\x0c" . ("\xff" x ($mode eq 'chunk' ? 107 : 115)) . "\x80";
                substr($data, 5, 0, pack('N', length $filler) . $filler);
            }
        }
    }
    if ($width < 4) {
        my $source = substr($data, 5, length($data), '');
        while (length $source) {
            my $len = unpack('N', substr($source, 0, 4, ''));
            die "unexpected NAL length $len" unless $len && $len < 256**$width && $len <= length($source);
            $data .= substr(pack('N', $len), -$width) . substr($source, 0, $len, '');
        }
    }
    tag($ms, $data);
}
if ($mode eq 'refresh' || $mode eq 'switch' || $mode eq 'multi') {
    my ($new, @frames) = clip($refresh);
    if ($mode eq 'refresh') {
        tag(2000, $new);
    } else {
        substr($frames[0][1], 5, 0, join('', parameter_sets($new)));
    }
    for (@frames) {
        last if $mode eq 'multi' && $_->[0] >= 1000;
        tag(2000 + $_->[0], $_->[1]);
    }
    if ($mode eq 'multi') {
        # Return to the first parameter set ID, without retransmitting it.
        tag($_->[0], $_->[1]) for grep { $_->[0] >= 3000 } @video;
    }
}
