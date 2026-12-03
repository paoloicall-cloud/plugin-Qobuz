#!/usr/bin/perl
# Broken streams from the Qobuz CDN must never leave the player waiting forever (ProtocolHandler::getNextTrack).
#   LMS_SERVER=<Lyrion server folder> perl t/truncated.t
#
# The HTTP client is Lyrion's own (Slim::Networking::Async::HTTP and its sockets, loaded from LMS_SERVER), driven by a
# small select loop and timers written here, against fake CDN servers on 127.0.0.1:
#   - truncated: answers 200 with a Content-Length of 133376609, sends one byte ("f") and closes (seen on 03/12/2026);
#   - silent:    accepts the connection and never answers;
#   - trickle:   sends the headers, then one byte every half second, forever;
#   - good:      sends a whole FLAC header.
# Each case gives the URL of one server per Qobuz format, so the test also checks which formats are tried.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";

use LMSMock;
use Test::More;
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(time);
use File::Temp qw(tempdir);

package main;
use constant { SCANNER => 0, RESIZER => 0, ISWINDOWS => 0, ISMAC => 0, TRANSCODING => 0, PERFMON => 0, DEBUGLOG => 0,
               INFOLOG => 0, STATISTICS => 0, SB1SLIMP3SYNC => 0, WEBUI => 0, NOMYSB => 1, LOCALFILE => 0,
               NOBROWSECACHE => 0, SLIM_SERVICE => 0, NOUPNP => 1, ISACTIVEPERL => 0 };
BEGIN { $main::VERSION = '9.1.1'; require Slim::Utils::Versions; }

# --- Lyrion's real HTTP client, with a small event loop -----------------------------------------------------------

$LMSMock::REAL{$_} = 1 for qw(Slim/Networking/Async.pm Slim/Networking/Async/HTTP.pm
                              Slim/Networking/Async/Socket.pm Slim/Networking/Async/Socket/HTTP.pm);

{
	package Slim::Utils::Timers;
	$INC{'Slim/Utils/Timers.pm'} = __FILE__;
	our @TIMERS;
	sub import {}
	sub setTimer {
		my ($obj, $when, $sub, @args) = @_;
		push @TIMERS, { key => (defined $obj ? "$obj" : ''), obj => $obj, when => $when, sub => $sub, args => \@args };
		return 1;
	}
	sub killTimers {
		my ($obj, $sub) = @_;
		return unless $sub;
		my $key = defined $obj ? "$obj" : '';
		my $n = 0;
		for (grep { $_->{key} eq $key && $_->{sub} == $sub } @TIMERS) { $_->{dead} = 1; $n++ }
		@TIMERS = grep { !$_->{dead} } @TIMERS;
		return $n;
	}
	sub fire {
		my $now = Time::HiRes::time();
		my @due = grep { $_->{when} <= $now } @TIMERS;
		@TIMERS = grep { $_->{when} > $now } @TIMERS;
		for (@due) { $_->{sub}->($_->{obj}, @{ $_->{args} }) unless $_->{dead} }
	}
}

{
	package Slim::Networking::Select;
	$INC{'Slim/Networking/Select.pm'} = __FILE__;
	our (%READ, %WRITE);
	sub import {}
	sub addRead     { $READ{$_[0]}  = [ @_ ] if defined $_[0] }
	sub removeRead  { delete $READ{$_[0]}  if defined $_[0] }
	sub addWrite    { $WRITE{$_[0]} = [ @_ ] if defined $_[0] }
	sub removeWrite { delete $WRITE{$_[0]} if defined $_[0] }
	sub addError {} sub removeError {} sub removeWriteNoBlockQ {}
	sub writeNoBlock { my ($socket, $ref) = @_; syswrite($socket, $$ref) if $socket && $socket->opened }
	# one turn: ready sockets get their callback as in Lyrion's IO::Select, ie. ($socket, @passthrough)
	sub turn {
		my ($wait, @extra) = @_;
		my $r = IO::Select->new(map { $_->[0] } values %READ);
		my $w = IO::Select->new(map { $_->[0] } values %WRITE);
		$r->add(@extra) if @extra;
		my ($canRead, $canWrite) = IO::Select->select($r, $w, undef, $wait);
		my @ready;
		for my $s (@{ $canWrite || [] }) { push @ready, $WRITE{$s} if $WRITE{$s} }
		for my $s (@{ $canRead  || [] }) { push @ready, $READ{$s} ? $READ{$s} : [ $s ] }
		return @ready;
	}
}

{
	package Slim::Utils::Network;
	$INC{'Slim/Utils/Network.pm'} = __FILE__;
	sub import {}
	sub blocking { my ($sock, $on) = @_; $sock->blocking($on) }
	sub ip_is_ipv4 { $_[0] =~ /^\d+\.\d+\.\d+\.\d+$/ }
}

# parseFlacHeader as in Lyrion (Slim::Utils::Scanner::Remote): it waits for 32 kB before it looks at the data
# (Slim::Formats::FLAC::parseStream returns -1 below that), then calls back. Audio::Scan is replaced by "starts with fLaC".
{
	package Slim::Utils::Scanner::Remote;
	$INC{'Slim/Utils/Scanner/Remote.pm'} = __FILE__;
	our $CALLS = 0;
	sub parseFlacHeader {
		my ($http, $dataref, $track, $args) = @_;
		$CALLS++;
		$args->{_scanbuf} .= $$dataref;
		return 1 if length $args->{_scanbuf} < 32 * 1024;
		$track->content_type('flc');
		$track->{header} = $args->{_scanbuf} =~ /^fLaC/ ? 'ok' : 'unreadable';
		$args->{cb}->($track, undef, @{ $args->{pt} || [] });
		return 0;
	}
}

$LMSMock::PREFS{remotestreamtimeout} = 5;
$LMSMock::PREFS{maxRedirects} = 7;
$LMSMock::PREFS{cachedir} = tempdir(CLEANUP => 1);

require Plugins::Qobuz::API::Common;
require Plugins::Qobuz::API;
require Plugins::Qobuz::Plugin;
require Plugins::Qobuz::ProtocolHandler;
require Slim::Networking::Async::HTTP;
Slim::Networking::Async::HTTP->init;

ok(Plugins::Qobuz::ProtocolHandler::CAN_FLAC_SEEK(), 'the header check is on (Lyrion 9.1.1 with parseFlacHeader)');

# short times for the test; the plugin uses 10 and 15 s
no warnings "once";
$Plugins::Qobuz::ProtocolHandler::HEADER_TIMEOUT  = 2;
$Plugins::Qobuz::ProtocolHandler::HEADER_DEADLINE = 3;

my $ME = 111;
$LMSMock::PREFS{accounts} = { $ME => { token => 'TOKEN', userdata => { id => $ME, login => 'tester', display_name => 'Tester' } } };
Plugins::Qobuz::API->init(unpack('H*', '123456789secret'));

# --- fake CDN servers ---------------------------------------------------------------------------------------------

my %SERVERS;    # kind => listening socket
my %CONNS;      # client socket => { kind, in, next }
my %HITS;       # kind => number of requests

for my $kind (qw(truncated silent trickle good closed)) {
	my $l = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', ReuseAddr => 1) or die $!;
	$l->blocking(0);
	$SERVERS{$kind} = $l;
}
# a port where nothing listens
my $closedPort = $SERVERS{closed}->sockport;
close delete $SERVERS{closed};

sub cdnUrl {
	my ($kind) = @_;
	my $port = $kind eq 'closed' ? $closedPort : $SERVERS{$kind}->sockport;
	return "http://127.0.0.1:$port/file?uid=1&eid=2&fmt=7&profile=raw&app_id=3&cid=4&etsp=5&hmac=SIGNED";
}

sub serve {
	my ($s) = @_;
	if (my ($kind) = grep { $SERVERS{$_} == $s } keys %SERVERS) {
		my $c = $s->accept or return;
		$c->blocking(0);
		$CONNS{$c} = { sock => $c, kind => $kind, in => '' };
		return;
	}
	my $conn = $CONNS{$s} or return;
	my $n = sysread($s, my $buf, 4096);
	if (!$n) { delete $CONNS{$s}; close $s; return }
	$conn->{in} .= $buf;
	return if $conn->{answered} || $conn->{in} !~ /\r\n\r\n/;
	$conn->{answered} = 1;
	$HITS{$conn->{kind}}++;

	if ($conn->{kind} eq 'truncated') {
		syswrite($s, "HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: 133376609\r\n\r\nf");
		delete $CONNS{$s}; close $s;
	}
	elsif ($conn->{kind} eq 'good') {
		my $body = 'fLaC' . ("\0" x (64 * 1024));
		syswrite($s, "HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: " . length($body) . "\r\n\r\n");
		my $off = 0;
		$s->blocking(1);
		while ($off < length $body) { my $w = syswrite($s, $body, 16384, $off); last unless $w; $off += $w }
		$s->blocking(0);
		delete $CONNS{$s}; close $s;
	}
	elsif ($conn->{kind} eq 'trickle') {
		syswrite($s, "HTTP/1.1 200 OK\r\nContent-Type: audio/flac\r\nContent-Length: 133376609\r\n\r\n");
		$conn->{next} = time() + 0.5;
	}
	# silent: never answers
}

sub trickle {
	for my $conn (values %CONNS) {
		next unless $conn->{kind} eq 'trickle' && $conn->{next} && $conn->{next} <= time();
		syswrite($conn->{sock}, 'x');
		$conn->{next} = time() + 0.5;
	}
}

sub closeAll { close $_->{sock} for values %CONNS; %CONNS = () }

# run the loop until $done->() is true, at most $max seconds; returns the time it took
sub runUntil {
	my ($done, $max) = @_;
	my $start = time();
	while (!$done->() && time() - $start < $max) {
		my @ready = Slim::Networking::Select::turn(0.05, values %SERVERS, map { $_->{sock} } values %CONNS);
		for my $r (@ready) {
			my ($s, $cb) = @$r;
			if ($cb) { eval { $cb->($s, @{ ${*$s}{passthrough} || [] }) }; diag("callback died: $@") if $@ }
			else     { serve($s) }
		}
		trickle();
		Slim::Utils::Timers::fire();
	}
	return time() - $start;
}

# --- fake player and Qobuz API ------------------------------------------------------------------------------------

{
	package FakeTrack;
	sub new { bless { url => $_[1] }, $_[0] }
	sub url { $_[0]->{url} }
	sub content_type { my $s = shift; $s->{content_type} = shift if @_; $s->{content_type} }
}
{
	package FakeClient;
	our @ISA = ('LMSMock::Client');
	sub syncGroupActiveMembers { ($_[0]) }
	sub maxSupportedSamplerate { 384_000 }
}
{
	package FakeSong;
	sub new { my ($class, $url, $client) = @_; bless { track => FakeTrack->new($url), client => $client, data => {} }, $class }
	sub currentTrack { $_[0]->{track} }
	sub track { $_[0]->{track} }
	sub master { $_[0]->{client} }
	sub streamUrl { my $s = shift; $s->{streamUrl} = shift if @_; $s->{streamUrl} }
	sub bitrate { my $s = shift; $s->{bitrate} = shift if @_; $s->{bitrate} }
	sub pluginData { my ($s, $k, $v) = @_; $s->{data}->{$k} = $v if @_ > 2; $s->{data}->{$k} }
}

my %MIME = (27 => 'audio/flac', 7 => 'audio/flac', 6 => 'audio/flac', 5 => 'audio/mpeg');
my %BITS = (27 => [24, 192], 7 => [24, 96], 6 => [16, 44.1], 5 => [undef, undef]);

# $servers: format => kind of server for that format
sub fakeQobuz {
	my ($servers) = @_;
	LMSMock::qobuz('track/getFileUrl' => sub {
		my $p = shift;
		my $f = $p->{format_id};
		my $kind = $servers->{$f} || 'good';
		return (400, { status => 'error', code => 400, message => 'Invalid format' }) if $kind eq 'refused';
		return (200, { track_id => $p->{track_id}, format_id => $f, mime_type => $MIME{$f},
		               bit_depth => $BITS{$f}->[0], sampling_rate => $BITS{$f}->[1], url => cdnUrl($kind) });
	});
}

sub play {
	my ($url, $servers, $max) = @_;
	LMSMock::reset();
	%HITS = ();
	fakeQobuz($servers);
	my $client = FakeClient->new;
	my $song = FakeSong->new($url, $client);
	my %r;
	Plugins::Qobuz::ProtocolHandler->getNextTrack($song, sub { $r{ok}++ }, sub { $r{error} = [ @_ ] });
	$r{secs} = runUntil(sub { $r{ok} || $r{error} }, $max || 30);
	closeAll();
	$r{song} = $song;
	$r{formats} = join(',', map { $_->{params}->{format_id} } LMSMock::requests('track/getFileUrl'));
	return \%r;
}

sub calls { ($_[0]->{ok} || 0) + ($_[0]->{error} ? 1 : 0) }

# --- the cases ------------------------------------------------------------------------------------------------------

$LMSMock::PREFS{preferredFormat} = 7;

{
	my $r = play('qobuz://209446467.flac', { 7 => 'good' });
	is($r->{ok}, 1, 'good stream: the track starts');
	is($r->{formats}, '7', 'good stream: format 7 only');
	is($r->{song}->track->content_type, 'flc', 'good stream: header read by parseFlacHeader');
	like($r->{song}->streamUrl, qr/127\.0\.0\.1/, 'good stream: stream URL set');
	ok($r->{secs} < 2, sprintf('good stream: quick (%.2f s)', $r->{secs}));
}

{
	# what happened on 03/12: the old code waited here forever
	my $r = play('qobuz://209446467.flac', { 7 => 'truncated', 6 => 'good' });
	is($r->{ok}, 1, 'truncated 24/96: the track starts anyway');
	is($r->{formats}, '7,6', 'truncated 24/96: tried again in 16/44.1');
	is($r->{song}->pluginData('samplerate'), 44.1, 'truncated 24/96: the song says 16/44.1');
	is($HITS{truncated}, 1, 'truncated 24/96: one request to the broken file');
	ok($r->{secs} < 2, sprintf('truncated 24/96: no waiting (%.2f s)', $r->{secs}));
	ok(!$LMSMock::CACHE{'trackUrl_209446467_7'}, 'truncated 24/96: the broken link is forgotten');
	ok($LMSMock::CACHE{'trackUrl_209446467_6'}, 'truncated 24/96: the good link is kept');
	ok(grep({ /no FLAC header in format 7/ } @LMSMock::LOG), 'truncated 24/96: a warning in the log');
	ok(!grep({ /SIGNED|hmac/ } @LMSMock::LOG), 'truncated 24/96: no signed link in the log');
}

{
	$LMSMock::PREFS{preferredFormat} = 27;
	my $r = play('qobuz://1.flac', { 27 => 'truncated', 7 => 'truncated', 6 => 'truncated', 5 => 'good' });
	is($r->{ok}, 1, 'all FLAC truncated: the track starts in mp3');
	is($r->{formats}, '27,7,6,5', 'all FLAC truncated: 27, 7, 6, then 5');
	is($r->{song}->pluginData('fallbackMp3'), 1, 'all FLAC truncated: marked as played in mp3');
	is(Plugins::Qobuz::ProtocolHandler->formatOverride($r->{song}), 'mp3', 'all FLAC truncated: Lyrion opens it as mp3');
	is($r->{song}->bitrate, 320_000, 'all FLAC truncated: mp3 bitrate for seeking');
	ok($r->{secs} < 2, sprintf('all FLAC truncated: no waiting (%.2f s)', $r->{secs}));
}

{
	# Qobuz may give less than asked: go on below what it really gave
	LMSMock::reset();
	my $r = do {
		%HITS = ();
		LMSMock::qobuz('track/getFileUrl' => sub {
			my $p = shift;
			my $f = $p->{format_id} == 27 ? 7 : $p->{format_id};
			return (200, { format_id => $f, mime_type => $MIME{$f}, bit_depth => $BITS{$f}->[0], sampling_rate => $BITS{$f}->[1],
			               url => cdnUrl($f == 7 ? 'truncated' : 'good') });
		});
		my $song = FakeSong->new('qobuz://2.flac', FakeClient->new);
		my %r;
		Plugins::Qobuz::ProtocolHandler->getNextTrack($song, sub { $r{ok}++ }, sub { $r{error} = [ @_ ] });
		$r{secs} = runUntil(sub { $r{ok} || $r{error} }, 30);
		closeAll();
		$r{formats} = join(',', map { $_->{params}->{format_id} } LMSMock::requests('track/getFileUrl'));
		\%r;
	};
	is($r->{formats}, '27,6', 'asked 27, got 7 truncated: next try is 6, not 7 again');
	is($r->{ok}, 1, 'asked 27, got 7 truncated: the track starts');
}

{
	$LMSMock::PREFS{preferredFormat} = 7;
	my $r = play('qobuz://3.flac', { 7 => 'silent', 6 => 'good' }, 30);
	is($r->{ok}, 1, 'silent server: the track starts in the next format');
	is($r->{formats}, '7,6', 'silent server: 7 then 6');
	ok($r->{secs} < 4, sprintf('silent server: given up within the time limit (%.2f s)', $r->{secs}));
}

{
	my $r = play('qobuz://4.flac', { 7 => 'trickle', 6 => 'good' }, 30);
	is($r->{ok}, 1, 'server sending one byte at a time: the track starts in the next format');
	ok($r->{secs} >= 2.5 && $r->{secs} < 4.5, sprintf('server sending one byte at a time: stopped by the deadline (%.2f s)', $r->{secs}));
}

{
	my $r = play('qobuz://5.flac', { 7 => 'closed', 6 => 'good' }, 30);
	is($r->{ok}, 1, 'nothing listening: the track starts in the next format');
	ok($r->{secs} < 4, sprintf('nothing listening: given up within the time limit (%.2f s)', $r->{secs}));
}

{
	# the lower format can't be had either: a clean error, so Lyrion goes on with the next track
	my $r = play('qobuz://11.flac', { 7 => 'truncated', 6 => 'refused' });
	ok($r->{error} && !$r->{ok}, 'truncated 7, 6 refused by Qobuz: error callback, Lyrion skips the track');
	is($r->{formats}, '7,6', 'truncated 7, 6 refused by Qobuz: 7 then 6');
	ok($r->{secs} < 2, sprintf('truncated 7, 6 refused by Qobuz: no waiting (%.2f s)', $r->{secs}));
}

{
	# every FLAC format broken: mp3 is the last resort; it has no header to check, Lyrion just plays it
	my $r = play('qobuz://6.flac', { 7 => 'truncated', 6 => 'silent', 5 => 'truncated' }, 30);
	ok($r->{ok}, 'truncated 7, silent 6: mp3 is not checked, Lyrion tries it (and skips it if broken)');
	is($r->{formats}, '7,6,5', 'truncated 7, silent 6: down to 5');
}

{
	# a .flac track when the account (or the settings) only allow 16/44.1: nothing lower in FLAC, then mp3
	$LMSMock::PREFS{preferredFormat} = 6;
	my $r = play('qobuz://7.flac', { 6 => 'truncated', 5 => 'good' });
	is($r->{formats}, '6,5', 'preference 6, truncated: then mp3');
	is($r->{ok}, 1, 'preference 6, truncated: starts in mp3');
}

{
	# an .mp3 track is never header-checked
	$LMSMock::PREFS{preferredFormat} = 5;
	my $r = play('qobuz://8.mp3', { 5 => 'truncated' });
	is($r->{ok}, 1, '.mp3 track: starts at once');
	is($r->{formats}, '5', '.mp3 track: format 5 only');
	is($HITS{truncated} // 0, 0, '.mp3 track: no header request');
	is($r->{song}->pluginData('fallbackMp3'), 0, '.mp3 track: not a fallback');
}

{
	# Qobuz refuses the track: an error at once, as before
	$LMSMock::PREFS{preferredFormat} = 7;
	LMSMock::reset();
	LMSMock::qobuz('track/getFileUrl' => sub { (404, { status => 'error', code => 404, message => 'No track' }) });
	my $song = FakeSong->new('qobuz://9.flac', FakeClient->new);
	my %r;
	Plugins::Qobuz::ProtocolHandler->getNextTrack($song, sub { $r{ok}++ }, sub { $r{error} = [ @_ ] });
	runUntil(sub { $r{ok} || $r{error} }, 5);
	ok($r{error} && !$r{ok}, 'Qobuz refuses the track: error callback');
}

{
	# the callbacks are called exactly once, even when Lyrion's own timers fire later
	$LMSMock::PREFS{preferredFormat} = 7;
	LMSMock::reset();
	fakeQobuz({ 7 => 'silent', 6 => 'truncated', 5 => 'good' });
	my $song = FakeSong->new('qobuz://10.flac', FakeClient->new);
	my ($ok, $err) = (0, 0);
	Plugins::Qobuz::ProtocolHandler->getNextTrack($song, sub { $ok++ }, sub { $err++ });
	runUntil(sub { 0 }, 8);    # keep the loop going after the end, until every timer has fired
	closeAll();
	is($ok + $err, 1, 'callbacks: exactly one call in all');
	is($ok, 1, 'callbacks: the success one');
}

is(Plugins::Qobuz::ProtocolHandler::_maskUrl(cdnUrl('good')), 'http://127.0.0.1:' . $SERVERS{good}->sockport . '/file?...', 'signed links are masked');

done_testing();
