#!/usr/bin/perl
# Seeking inside a Qobuz FLAC track (ProtocolHandler: getSeekData, parseHeaders, sysread, the _flac* helpers and the
# renewal of the signed link), without network.
#   LMS_SERVER=<Lyrion server folder> perl t/seek.t
#
# - t/data/strobe_header.flac: the real header of "Strobe" (Deadmau5, 16 bit / 44.1 kHz) as Qobuz sends it,
#   STREAMINFO and SEEKTABLE only (1198 bytes, no audio, no text). Read on 03/12/2026: Lyrion's average bitrate put
#   150 s at 193.4 s.
# - t/data/chacruna_header.flac: the real header of "Chacruna" (Romulus, qobuz://41583619.flac, 24 bit / 48 kHz),
#   STREAMINFO and SEEKTABLE only (856 bytes). The track that stopped at every seek on Morph PC 2.1.8 (03/12/2026).
# - FLACs made here, 16/44.1 and 24/48, stereo, block of 4608 like Qobuz; a quiet intro (CONSTANT frames of a few
#   bytes) then full frames (VERBATIM), so the average bitrate is wrong like in "Strobe". Every frame carries its
#   number in its samples. A seek table every 10 frames. One frame hides a fake frame header with a valid CRC.
# - The stream is opened as Lyrion does it: the status line and the headers are read one byte at a time through the
#   plugin's sysread (for https IO::Socket::SSL ties the handle to it), then parseHeaders, then the body in chunks of
#   random size, with EINTR now and then. Until 99.1.2 the status line was dropped while looking for the frame and
#   Lyrion stopped the track ("Invalid response code (fLaC...)").

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";

use LMSMock;
use Test::More;
use Symbol qw(gensym);

package main;
use constant { SCANNER => 0, RESIZER => 0, ISWINDOWS => 0, ISMAC => 0, TRANSCODING => 0, PERFMON => 0, DEBUGLOG => 0,
               INFOLOG => 0, STATISTICS => 0, SB1SLIMP3SYNC => 0, WEBUI => 0, NOMYSB => 1, LOCALFILE => 0,
               NOBROWSECACHE => 0, SLIM_SERVICE => 0, NOUPNP => 1, ISACTIVEPERL => 0 };
BEGIN { $main::VERSION = '9.1.1'; require Slim::Utils::Versions; }

# Lyrion 8 or later (CAN_FLAC_SEEK): the header check and Lyrion's own seek for FLAC
{
	package Slim::Utils::Scanner::Remote;
	$INC{'Slim/Utils/Scanner/Remote.pm'} = __FILE__;
	sub parseFlacHeader {}
}

# timers, recorded: { obj, when, code, args }
{
	package Slim::Utils::Timers;
	$INC{'Slim/Utils/Timers.pm'} = __FILE__;
	our @TIMERS;
	sub setTimer { my ($obj, $when, $code, @args) = @_; push @TIMERS, { obj => $obj, when => $when, code => $code, args => \@args } }
	sub killTimers { my ($obj, $code) = @_; @TIMERS = grep { !($_->{obj} == $obj && $_->{code} == $code) } @TIMERS }
}

# what Lyrion's HTTPS class gives to the plugin's sysread: what the server sends, in chunks of random size
our $SUPER_FALLBACK;
{
	package Slim::Player::Protocols::HTTPS;
	no warnings 'redefine';
	sub sysread {
		my $self = $_[0];
		my $src = ${*$self}{_test};
		# a socket: only what has arrived (avail), one TLS record (16 kB) at most per read, then "would block"
		if (defined $src->{avail}) {
			my $left = ($src->{avail} < length $src->{data} ? $src->{avail} : length $src->{data}) - $src->{at};
			if ($left <= 0 && $src->{at} < length $src->{data}) { $_[1] = ''; $! = Slim::Utils::Errno::EWOULDBLOCK(); return undef }
			my $n = 1 + int(rand(16384));
			$n = $_[2] if $n > $_[2];
			$n = $left if $n > $left;
			$_[1] = substr($src->{data}, $src->{at}, $n);
			$src->{at} += length $_[1];
			return length $_[1];
		}
		if ($src->{eintr}-- > 0) { $_[1] = ''; $! = 4; return undef }
		my $n = 1 + int(rand($_[2]));
		$_[1] = substr($src->{data}, $src->{at}, $n);
		$src->{at} += length $_[1];
		$src->{eintr} = int(rand(3));
		return length $_[1];
	}
	sub getSeekData { return $main::SUPER_FALLBACK }
	sub parseHeaders { 1 }
	sub client { my $s = shift; ${*$s}{client} }
	sub url { my $s = shift; ${*$s}{url} }
}

{
	package FakeSong;
	sub new { my ($c, %a) = @_; return bless { plugin => {}, %a }, $c }
	sub seekdata { $_[0]{seekdata} }
	sub pluginData { my ($s, $k, @v) = @_; $s->{plugin}{$k} = $v[0] if @v; return $s->{plugin}{$k} }
	sub startOffset { my ($s, @v) = @_; $s->{startOffset} = $v[0] if @v; return $s->{startOffset} }
	sub streamUrl { my ($s, @v) = @_; $s->{streamUrl} = $v[0] if @v; return $s->{streamUrl} }
	sub currentTrack { my $s = shift; return bless { url => $s->{url} }, 'FakeTrack' }
	sub bitrate { my ($s, @v) = @_; $s->{bitrate} = $v[0] if @v; $s->{bitrate} }
	sub master { $_[0]{client} }
	package FakeTrack;
	sub url { $_[0]{url} }
	package FakeClient;
	sub new { my ($c, $model) = @_; return bless { model => $model }, $c }
	sub model { $_[0]{model} }
	sub master { $_[0] }
	sub playingSong { $_[0]{playing} }
	sub streamingSong { $_[0]{streaming} }
	sub remoteStreamStartTime { my ($s, @v) = @_; $s->{start} = $v[0] if @v; $s->{start} }
	# a fake Qobuz for the stream links
	package FakeAPI;
	our (@ASKED, $NEXT_URL);
	sub getFileInfo { my ($s, $cb) = @_; $cb->({ mime_type => 'audio/mpeg', format_id => 5 }) }
	sub getFileUrl { my ($s, $cb, $id, $format, $client, $formatId) = @_; push @ASKED, [ $id, $format, $formatId ]; $cb->($NEXT_URL) }
	package Plugins::Qobuz::Plugin;
	sub getAPIHandler { bless {}, 'FakeAPI' }
}

require Plugins::Qobuz::API::Common;
require Plugins::Qobuz::ProtocolHandler;
{
	no warnings qw(redefine once);
	# the metadata, bitrate and reporting part of the headers: not about seeking
	*Plugins::Qobuz::ProtocolHandler::parseDirectHeaders = sub {};
}

my $PH = 'Plugins::Qobuz::ProtocolHandler';
srand(20261203);

# --- FLACs made here ---------------------------------------------------------------------------------------------------

my @CRC16 = map {
	my $c = $_ << 8;
	$c = ($c & 0x8000) ? (($c << 1) ^ 0x8005) & 0xffff : ($c << 1) & 0xffff for 1..8;
	$c;
} 0..255;
sub crc16 { my $c = 0; $c = (($c << 8) & 0xffff) ^ $CRC16[(($c >> 8) ^ $_) & 0xff] for unpack('C*', $_[0]); $c }

sub utf8num {
	my $n = shift;
	return pack('C', $n) if $n < 0x80;
	return pack('C2', 0xc0 | ($n >> 6), 0x80 | ($n & 0x3f)) if $n < 0x800;
	return pack('C3', 0xe0 | ($n >> 12), 0x80 | (($n >> 6) & 0x3f), 0x80 | ($n & 0x3f));
}

my %RATE_CODE = (44100 => 9, 48000 => 10);
my %BITS_CODE = (16 => 4, 24 => 6);

# a FLAC of $frames frames ($quiet quiet ones first): { rate, bps, block, total, file, header, audio, frameAt,
# streaminfo, info }
sub buildFlac {
	my (%o) = @_;
	my $F = { block => 4608, frames => 300, quiet => 120, fakeIn => 200, %o };
	my ($rate, $bps, $block) = @$F{qw(rate bps block)};

	my $frameHeader = sub {
		my $n = shift;
		my $h = "\xff\xf8" . pack('CC', 0x50 | $RATE_CODE{$rate}, 0x10 | ($BITS_CODE{$bps} << 1)) . utf8num($n);
		return $h . pack('C', Plugins::Qobuz::ProtocolHandler::_crc8($h));
	};
	my $sample = $bps == 24 ? sub { substr(pack('N', $_[0]), 1) } : sub { pack('n', $_[0]) };
	my $right = join '', map { $sample->($_) } 0 .. $block - 1;

	my ($audio, @frameAt) = ('');
	for my $n (0 .. $F->{frames} - 1) {
		my $body;
		if ($n < $F->{quiet}) {
			# CONSTANT subframes: the value is the frame number
			$body = "\x00" . $sample->($n) . "\x00" . $sample->($n);
		} else {
			# VERBATIM subframes: left = frame number, right = position in the frame
			my $left = $sample->($n) x $block;
			if ($n == $F->{fakeIn}) {
				my $fake = $frameHeader->(250);
				substr($left, 1000, length $fake, $fake);
			}
			$body = "\x02" . $left . "\x02" . $right;
		}
		my $f = $frameHeader->($n) . $body;
		push @frameAt, length $audio;
		$audio .= $f . pack('n', crc16($f));
	}

	my $total = $F->{frames} * $block;
	my $streaminfo = pack('nn', $block, $block) . "\0\0\0\0\0\0"
		. pack('NN', ($rate << 12) | (1 << 9) | (($bps - 1) << 4) | int($total / 4294967296), $total % 4294967296) . ("\x11" x 16);
	my $seektable = join '', map { pack('NNNNn', 0, $_ * $block, 0, $frameAt[$_], $block) } grep { $_ % 10 == 0 } 0 .. $F->{frames} - 1;
	$seektable .= pack('NNNNn', 0xffffffff, 0xffffffff, 0, 0, 0);    # a placeholder point
	my $header = 'fLaC' . pack('C', 0x00) . substr(pack('N', 34), 1) . $streaminfo
		. pack('C', 0x83) . substr(pack('N', length $seektable), 1) . $seektable;

	@$F{qw(total streaminfo header audio frameAt)} = ($total, $streaminfo, $header, $audio, \@frameAt);
	$F->{file} = $header . $audio;
	$F->{info} = Plugins::Qobuz::ProtocolHandler::_flacSeekInfo($F->{file});
	return $F;
}

# the header the plugin puts in front for Morph PC, starting at sample $start
sub flacHeaderFor {
	my ($F, $start) = @_;
	my $left = $F->{total} - $start;
	return 'fLaC' . pack('C', 0x80) . substr(pack('N', 34), 1) . substr($F->{streaminfo}, 0, 10)
		. pack('NN', ($F->{rate} << 12) | (1 << 9) | (($F->{bps} - 1) << 4) | int($left / 4294967296), $left % 4294967296) . ("\0" x 16);
}

# the first frame number in a stream (after an optional header)
sub firstFrame {
	my ($F, $s) = @_;
	my $at = substr($s, 0, 4) eq 'fLaC' ? 42 : 0;
	my $frame = Plugins::Qobuz::ProtocolHandler::_flacFrameAt($F->{info}, \$s, $at);
	return $frame ? $frame->{sample} / $F->{block} : undef;
}

my $F16 = buildFlac(rate => 44100, bps => 16);
my $F24 = buildFlac(rate => 48000, bps => 24);

# --- _flacSeekInfo -----------------------------------------------------------------------------------------------------

for my $F ($F16, $F24) {
	my $info = $F->{info};
	my $n = "$F->{bps}/$F->{rate}";
	ok($info, "$n: the header made here is read");
	is($info->{rate}, $F->{rate}, "$n: sample rate");
	is($info->{bps}, $F->{bps}, "$n: bits");
	is($info->{total}, $F->{total}, "$n: total samples");
	is($info->{audioOffset}, length $F->{header}, "$n: first frame offset");
	is(scalar @{ $info->{points} }, 30, "$n: seek points, placeholder left out");
}
is(Plugins::Qobuz::ProtocolHandler::_flacSeekInfo(substr($F16->{header}, 0, 100)), undef, 'metadata cut short: no seek info');
is(Plugins::Qobuz::ProtocolHandler::_flacSeekInfo("\xff\xf8\x59\x18" . ("\0" x 100)), undef, 'no fLaC: no seek info');

sub readData { open my $fh, '<:raw', "$FindBin::Bin/data/$_[0]" or die "t/data/$_[0]: $!"; local $/; <$fh> }

my $real = Plugins::Qobuz::ProtocolHandler::_flacSeekInfo(readData('strobe_header.flac'));
ok($real, 'the real header of Strobe is read');
is($real->{total}, 27966074, 'Strobe: total samples (634.151 s)');
is($real->{audioOffset}, 1198, 'Strobe: first frame at byte 1198');
is(scalar @{ $real->{points} }, 64, 'Strobe: 64 seek points');
is_deeply($real->{points}[14], [6174720, 10241625], 'Strobe: the point at 140.0 s');

my $sd = Plugins::Qobuz::ProtocolHandler::_flacSeekData($real, 150);
is($sd->{sourceStreamOffset}, 1198 + 10241625, 'Strobe, 150 s: from the seek point at 140.0 s (the average bitrate gave about byte 16.1 M, 193.4 s)');
is(sprintf('%.3f', $sd->{timeOffset}), '140.016', 'Strobe, 150 s: time of the seek point');
$sd = Plugins::Qobuz::ProtocolHandler::_flacSeekData($real, 400);
is($sd->{sourceStreamOffset}, 1198 + 38643943, 'Strobe, 400 s: from the seek point at 390.1 s (the average bitrate gave 424.6 s)');
is(Plugins::Qobuz::ProtocolHandler::_flacSeekData($real, 700), undef, 'Strobe, past the end: no seek data');

my $chacruna = Plugins::Qobuz::ProtocolHandler::_flacSeekInfo(readData('chacruna_header.flac'));
ok($chacruna, 'the real header of Chacruna (24/48) is read');
is($chacruna->{rate}, 48000, 'Chacruna: 48 kHz');
is($chacruna->{bps}, 24, 'Chacruna: 24 bit');
is($chacruna->{channels}, 2, 'Chacruna: stereo');
is($chacruna->{audioOffset}, 856, 'Chacruna: first frame at byte 856');
is($chacruna->{total}, 21527071, "Chacruna: 448.48 s (Lyrion shows 448), $chacruna->{total} samples");
is(scalar @{ $chacruna->{points} }, 45, 'Chacruna: 45 seek points');
$sd = Plugins::Qobuz::ProtocolHandler::_flacSeekData($chacruna, 224);
is(sprintf('%.3f', $sd->{timeOffset}), '220.032', 'Chacruna, 224 s: from the seek point at 220.032 s (as in the log of Lyrion on the PC)');
my ($pt) = grep { $_->[0] == 220.032 * 48000 } @{ $chacruna->{points} };
is($sd->{sourceStreamOffset}, 856 + $pt->[1], 'Chacruna, 224 s: Range from the frame of that point');
is(Plugins::Qobuz::ProtocolHandler::_flacHeader($chacruna, 224 * 48000) =~ /^fLaC/ ? 1 : 0, 1, 'Chacruna: header for Morph PC made');
my $hc = Plugins::Qobuz::ProtocolHandler::_flacSeekInfo(Plugins::Qobuz::ProtocolHandler::_flacHeader($chacruna, 224 * 48000));
is_deeply([ @$hc{qw(rate bps channels total)} ], [ 48000, 24, 2, $chacruna->{total} - 224 * 48000 ], 'Chacruna: header for Morph PC keeps 48 kHz, 24 bit, stereo, with the samples left');

# --- opening the stream and reading it ---------------------------------------------------------------------------------

# Seek to $a{time} and open the stream as Lyrion does. $a{response}: 206 (the range asked for, the default), 200 (the
# server ignores Range and sends the whole file) or 'earlier' (a range starting 5000 bytes before the one asked for).
sub seekAndStream {
	my (%a) = @_;
	my $F = $a{F} // $F16;
	my $song = FakeSong->new(url => 'qobuz://1765650.flac');
	$song->pluginData(flacSeek => $a{info} // $F->{info});
	$song->pluginData(fallbackMp3 => $a{mp3});
	my $client = FakeClient->new($a{model} // 'morphpc');
	my $seekdata = $PH->getSeekData($client, $song, $a{time});
	return { seekdata => $seekdata } unless $seekdata && defined $seekdata->{sourceStreamOffset};
	$song->{seekdata} = $seekdata;
	my %asked = %$seekdata;    # sysread changes timeOffset to where the audio starts

	my $len = length $F->{file};
	my $from = $seekdata->{sourceStreamOffset};
	my $head;
	if (($a{response} // 206) eq '200') {
		($from, $head) = (0, "HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: $len\r\n\r\n");
	}
	else {
		$from -= 5000 if ($a{response} // '') eq 'earlier';
		$head = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/flac\r\nContent-Range: bytes $from-" . ($len - 1) . "/$len\r\n"
			. 'Content-Length: ' . ($len - $from) . "\r\n\r\n";
	}

	my $sock = gensym;
	bless $sock, $PH;
	${*$sock}{song} = $song;
	${*$sock}{client} = $client;
	${*$sock}{_test} = { data => $head . substr($F->{file}, $from), at => 0, eintr => 0 };

	# Slim::Utils::Network::sysreadline: one byte at a time, again on EINTR
	my $readline = sub {
		my $line = '';
		while ($line !~ /\n$/) {
			my $r = $sock->sysread(my $c, 1);
			next if !defined $r;
			return $line if !$r;
			$line .= $c;
		}
		return $line;
	};
	my $status = $readline->();
	my @headers;
	while ((my $h = $readline->()) !~ /^[\r\n]+$/) { push @headers, $h }
	$sock->parseHeaders(@headers);

	# $a{burst}: a socket that gets $a{burst} bytes between two calls of Lyrion (0.4 s apart after an EINTR, 32 kB asked)
	my $src = ${*$sock}{_test};
	$src->{avail} = $src->{at} if $a{burst};
	my ($out, $calls, $toAudio) = ('', 0);
	while ($calls++ < 1_000_000) {
		$src->{avail} += $a{burst} if $a{burst};
		my $chunk = $a{burst} ? 32768 : 1 + int(rand(70000));
		my $r = $sock->sysread(my $buf, $chunk);
		if (!defined $r) { next }
		last if !$r;
		die "sysread gave more than asked" if length $buf > $chunk;
		$toAudio //= $calls if length $buf;
		$out .= $buf;
	}
	return { seekdata => $seekdata, asked => \%asked, out => $out, song => $song, client => $client, status => $status, headers => \@headers, toAudio => $toAudio };
}

for my $F ($F16, $F24) {
	my ($RATE, $BLOCK) = @$F{qw(rate block)};
	my $n = "$F->{bps}/" . ($RATE / 1000);
	for my $case (
		[ 'in the quiet intro', 5.3 ],
		[ 'just after the intro', 13.0 ],
		[ 'in the full part', 25.0 ],
		[ 'on a seek point', 230 * $BLOCK / $RATE ],
		[ 'one sample before a seek point', (230 * $BLOCK - 1) / $RATE ],
		[ 'across the fake frame header (frame 200 hides frame 250)', 255 * $BLOCK / $RATE + 0.01 ],
		[ 'in the last frame', ($F->{total} - 10) / $RATE ],
	) {
		my ($name, $time) = @$case;
		$name = "$n, $name";
		my $want = int(int($time * $RATE) / $BLOCK);
		my $r = seekAndStream(F => $F, time => $time);
		is($r->{status}, "HTTP/1.1 206 Partial Content\r\n", "$name: Lyrion reads the status line as the server sent it");
		is(scalar @{ $r->{headers} }, 3, "$name: and the headers");
		my $point = int($r->{asked}{timeOffset} * $RATE / $BLOCK + 0.5);
		ok($point <= $want && $want - $point < 10, "$name: Range from the seek point at or before (frame $point for frame $want)");
		is($r->{seekdata}{sourceStreamOffset}, length($F->{header}) + $F->{frameAt}[$point], "$name: Range offset is the frame of the point");
		is(firstFrame($F, $r->{out}), $want, "$name: the audio starts with the frame holding the asked sample (frame $want)");
		ok($r->{out} eq flacHeaderFor($F, $want * $BLOCK) . substr($F->{audio}, $F->{frameAt}[$want]), "$name: header, then the frames from there, byte for byte");
		is(sprintf('%.6f', $r->{song}->startOffset), sprintf('%.6f', $want * $BLOCK / $RATE), "$name: Lyrion shows where the audio starts");
		is(sprintf('%.6f', $r->{seekdata}{timeOffset}), sprintf('%.6f', $want * $BLOCK / $RATE), "$name: seek data has that time too");
	}
}

my $r = seekAndStream(time => 25.0, model => 'squeezelite');
is(substr($r->{out}, 0, 4), "\xff\xf8\x59\x18", 'other players: no header in front, frames only');
is(firstFrame($F16, $r->{out}), int(25.0 * 44100 / 4608), 'other players: the same first frame');

my $h = Plugins::Qobuz::ProtocolHandler::_flacSeekInfo(flacHeaderFor($F16, 100 * 4608));
is($h->{total}, $F16->{total} - 100 * 4608, 'header for Morph PC: the samples left');
is($h->{audioOffset}, 42, 'header for Morph PC: STREAMINFO only, 42 bytes');

# the server does not send the range asked for: the bytes before the seek point are dropped, same audio
for my $F ($F16, $F24) {
	for my $response ('200', 'earlier') {
		my $n = "$F->{bps}/" . ($F->{rate} / 1000) . ", Range answered with " . ($response eq '200' ? '200 and the whole file' : 'a range from 5000 bytes earlier');
		my $want = int(int(25.0 * $F->{rate}) / $F->{block});
		@LMSMock::LOG = ();
		my $r = seekAndStream(F => $F, time => 25.0, response => $response);
		ok($r->{out} eq flacHeaderFor($F, $want * $F->{block}) . substr($F->{audio}, $F->{frameAt}[$want]), "$n: the same audio, from frame $want");
		is(sprintf('%.6f', $r->{song}->startOffset), sprintf('%.6f', $want * $F->{block} / $F->{rate}), "$n: the right time");
		ok((grep { /FLAC seek: range from byte \d+ asked, the server sends from byte \d+/ } @LMSMock::LOG), "$n: written in the log");
	}
}

# a real socket: what has arrived is read in one call, so the audio comes after a few calls of Lyrion, not one per 16 kB
for my $F ($F16, $F24) {
	my $n = "$F->{bps}/" . ($F->{rate} / 1000);
	my $want = 229;    # 9 frames after the seek point of frame 220
	my $time = ($want * $F->{block} + 100) / $F->{rate};
	my $r = seekAndStream(F => $F, time => $time, burst => 100_000);
	my $skip = $F->{frameAt}[$want] - $F->{frameAt}[220];
	my $most = int($skip / 100_000) + 2;
	ok($r->{toAudio} && $r->{toAudio} <= $most, "$n, socket getting 100 kB every 0.4 s: audio at call $r->{toAudio} of Lyrion ($skip bytes to skip, at most $most calls; one read per call needed " . int($skip / 8192) . " on average)");
	ok($r->{out} eq flacHeaderFor($F, $want * $F->{block}) . substr($F->{audio}, $F->{frameAt}[$want]), "$n, socket: the same audio, byte for byte");
}

# no seek table: Lyrion's average bitrate (here a guess that lands too far), and the time shown becomes the real one
{
	my %noTable = (%{ $F16->{info} }, points => []);
	local $SUPER_FALLBACK = { sourceStreamOffset => length($F16->{header}) + $F16->{frameAt}[260], timeOffset => 13.0 };
	my $r = seekAndStream(time => 13.0, info => \%noTable);
	is($r->{seekdata}{flacTarget}, int(13.0 * 44100), 'no seek table: average bitrate, with the sample asked for');
	is(firstFrame($F16, $r->{out}), 260, 'no seek table: the stream starts where the average bitrate put it');
	is(sprintf('%.3f', $r->{song}->startOffset), sprintf('%.3f', 260 * 4608 / 44100), 'no seek table: Lyrion shows the real time, not 13.0 s');
}

# an mp3 track, or a .flac played as mp3: Lyrion's way, untouched
{
	local $SUPER_FALLBACK = { sourceStreamOffset => 12345, timeOffset => 13.0 };
	my $r = seekAndStream(time => 13.0, mp3 => 1);
	is_deeply($r->{seekdata}, { sourceStreamOffset => 12345, timeOffset => 13.0 }, 'played as mp3: seek data of Lyrion, no FLAC skip');
}

# no FLAC header read (no seek info): Lyrion's way, untouched
{
	local $SUPER_FALLBACK = { sourceStreamOffset => 777, timeOffset => 13.0 };
	my $song = FakeSong->new(url => 'qobuz://1765650.flac');
	my $sd = $PH->getSeekData(FakeClient->new('morphpc'), $song, 13.0);
	is_deeply($sd, { sourceStreamOffset => 777, timeOffset => 13.0 }, 'no seek info: seek data of Lyrion');
}

# a stream that ends before the frame
{
	my $song = FakeSong->new(url => 'qobuz://1.flac', seekdata => { flacTarget => $F16->{total} + 5 });
	$song->pluginData(flacSeek => $F16->{info});
	my $sock = gensym;
	bless $sock, $PH;
	${*$sock}{song} = $song;
	${*$sock}{client} = FakeClient->new('morphpc');
	${*$sock}{_flacBody} = 1;    # the headers have been read
	${*$sock}{_test} = { data => substr($F16->{audio}, $F16->{frameAt}[290]), at => 0, eintr => 0 };
	my ($r, $n) = (undef, 0);
	do { $r = $sock->sysread(my $buf, 65536) } while ((!defined $r || $r) && $n++ < 100000);
	is($r, 0, 'stream ended before the frame: end of stream, no garbage');
}

# --- the signed link ends after one hour: a new one is asked for while the track plays ---------------------------------

{
	my $now = time;
	my $link = sub { "https://streaming-qobuz-std.akamaized.net/file?uid=1&eid=41583619&fmt=27&etsp=$_[0]&hmac=x" };
	my $client = FakeClient->new('morphpc');
	my $song = FakeSong->new(url => 'qobuz://41583619.flac', client => $client, streamUrl => $link->($now + 3600));
	$client->{playing} = $song;
	my $timers = sub { grep { $_->{obj} == $song } @Slim::Utils::Timers::TIMERS };
	my $fire = sub { my ($t) = $timers->(); @Slim::Utils::Timers::TIMERS = grep { $_ != $t } @Slim::Utils::Timers::TIMERS; $t->{code}->($t->{obj}, @{ $t->{args} }) };

	is(Plugins::Qobuz::ProtocolHandler::_urlExpiry($link->(1796313639)), 1796313639, 'link: end time read from etsp');
	is(Plugins::Qobuz::ProtocolHandler::_urlExpiry('https://x/file?a=1'), undef, 'link without etsp: no end time');

	$PH->_keepUrlFresh($song, 41583619, 'flac', 27);
	my @t = $timers->();
	is(scalar @t, 1, 'a timer for the new link');
	is($t[0]{when}, $now + 3600 - 300, 'the new link is asked for 5 minutes before the old one ends');

	$LMSMock::CACHE{trackUrl_41583619_27} = $link->($now + 3600);
	$FakeAPI::NEXT_URL = $link->($now + 7200);
	@FakeAPI::ASKED = ();
	$fire->();
	is($song->streamUrl, $link->($now + 7200), 'the track now has the new link (a seek opens it)');
	is_deeply(\@FakeAPI::ASKED, [ [ 41583619, 'flac', 27 ] ], 'asked in the same Qobuz format (the seek table belongs to that file)');
	ok(!exists $LMSMock::CACHE{trackUrl_41583619_27}, 'the old link is no longer in the cache');
	@t = $timers->();
	is(scalar(@t) == 1 && $t[0]{when}, $now + 7200 - 300, 'and the next one is planned from the new link');

	@LMSMock::LOG = ();
	$FakeAPI::NEXT_URL = undef;
	$fire->();
	is($song->streamUrl, $link->($now + 7200), 'Qobuz gives no link: the link stays');
	@t = $timers->();
	ok(@t == 1 && abs($t[0]{when} - (time + 60)) < 2, 'and it is asked again in 60 s');
	ok((grep { /no new link from Qobuz/ } @LMSMock::LOG), 'written in the log');

	$client->{playing} = FakeSong->new;
	@FakeAPI::ASKED = ();
	$fire->();
	is(scalar @FakeAPI::ASKED, 0, 'the track no longer plays: nothing asked');
	is(scalar $timers->(), 0, 'and no timer left');

	$client->{playing} = $song;
	$song->streamUrl($link->(time + 100));
	$PH->_keepUrlFresh($song, 41583619, 'flac', 27);
	@t = $timers->();
	ok(@t == 1 && $t[0]{when} >= time + 59, 'a link that ends in less than 5 minutes: asked in 60 s, never in the past');
	$PH->_keepUrlFresh($song, 41583619, 'flac', 27);
	is(scalar $timers->(), 1, 'planned again: still one timer');

	$song->streamUrl('https://x/file?a=1');
	$PH->_keepUrlFresh($song, 41583619, 'flac', 27);
	is(scalar $timers->(), 0, 'a link without an end time: no timer');

	# getNextTrack plans it (here an mp3, so without the FLAC header check)
	@Slim::Utils::Timers::TIMERS = ();
	my $mp3 = FakeSong->new(url => 'qobuz://41583619.mp3', client => $client);
	$client->{playing} = $mp3;
	$FakeAPI::NEXT_URL = $link->($now + 3600);
	my $ok = 0;
	$PH->getNextTrack($mp3, sub { $ok++ }, sub { die "getNextTrack failed: @_" });
	is($ok, 1, 'getNextTrack: the track can play');
	my ($t) = grep { $_->{obj} == $mp3 } @Slim::Utils::Timers::TIMERS;
	ok($t && $t->{when} == $now + 3600 - 300 && $t->{args}[3] == 5, 'getNextTrack: the new link is planned, in the format Qobuz gave (5)');
}

done_testing();
