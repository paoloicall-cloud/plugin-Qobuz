package Plugins::Qobuz::ProtocolHandler;

# Handler for qobuz:// URLs

use strict;
use base qw(Slim::Player::Protocols::HTTPS);
use Scalar::Util qw(blessed);
use Text::Unidecode;

use Slim::Utils::Errno;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(string cstring);

use Plugins::Qobuz::API;
use Plugins::Qobuz::API::Common;
use Plugins::Qobuz::Reporting;

use constant MP3_BITRATE => 320_000;
use constant CAN_FLAC_SEEK => (Slim::Utils::Versions->compareVersions($::VERSION, '8.0.0') >= 0 && UNIVERSAL::can('Slim::Utils::Scanner::Remote', 'parseFlacHeader'));

use constant PAGE_URL_REGEXP => qr{(?:open|play)\.qobuz\.com/(.+)/([a-z0-9]+)};
Slim::Player::ProtocolHandlers->registerURLHandler(PAGE_URL_REGEXP, __PACKAGE__) if Slim::Player::ProtocolHandlers->can('registerURLHandler');

my $cache = Plugins::Qobuz::API::Common->getCache();
my $log   = logger('plugin.qobuz');
my $prefs = preferences('plugin.qobuz');

sub new {
	my $class  = shift;
	my $args   = shift;

	my $client    = $args->{client};
	my $song      = $args->{song};
	my $streamUrl = $song->streamUrl() || return;

	main::DEBUGLOG && $log->is_debug && $log->debug( 'Remote streaming Qobuz track: ' . $streamUrl );

	my $mime = $song->pluginData('mime');

	my $sock = $class->SUPER::new( {
		url     => $streamUrl,
		song    => $song,
		client  => $client,
#		bitrate => $mime =~ /flac/i ? 750_000 : MP3_BITRATE,
	} ) || return;

	${*$sock}{contentType} = $mime;

	return $sock;
}

sub canSeek { 1 }

sub getSeekDataByPosition {
	my $class = shift;
	$class->SUPER::getSeekDataByPosition(@_) if CAN_FLAC_SEEK;
}

sub getSeekData {
	my $class = shift;
	my ( $client, $song, $newtime ) = @_;

	my $url = $song->currentTrack()->url() || return;

	my ($id, $type) = $class->crackUrl($url);

	if ($type eq 'mp3' && !$song->bitrate()) {
		$song->bitrate(MP3_BITRATE);
	}

	# FLAC: from the SEEKTABLE of the header read in getNextTrack, not from the average bitrate (see _flacSeekData)
	my $flac = $type ne 'mp3' && !$song->pluginData('fallbackMp3') && $song->pluginData('flacSeek');
	if ($flac) {
		my $seekdata = _flacSeekData($flac, $newtime) || (CAN_FLAC_SEEK ? $class->SUPER::getSeekData(@_) : undef);
		if ($seekdata) {
			# the exact frame is picked while streaming (sysread)
			$seekdata->{flacTarget} = int($newtime * $flac->{rate});
			return $seekdata;
		}
	}

	return $class->SUPER::getSeekData(@_) if CAN_FLAC_SEEK;

	my $bitrate = $song->bitrate();

	return unless $bitrate;

	return {
		sourceStreamOffset => ( $bitrate * $newtime ) / 8,
		timeOffset         => $newtime,
	};
}

# --- Seeking inside a FLAC track -----------------------------------------------------------------------------------
#
# Lyrion seeks in a remote FLAC at "average bitrate x time" bytes. FLAC has no constant bitrate, so the audio starts
# far from the asked point while Lyrion shows the asked time: in "Strobe" (Deadmau5, 634 s, quiet intro) asking for
# 150 s gave audio from 193.4 s, and 400 s gave 424.6 s (frame numbers read in the stream on 03/12/2026).
#
# Qobuz files have a SEEKTABLE (sample number -> byte offset of a frame). The header read in getNextTrack keeps it
# (_flacSeekInfo); a seek starts at the last seek point at or before the asked time (_flacSeekData). While the stream
# is proxied, sysread then drops whole frames up to the one holding the asked sample, and sets the time Lyrion shows
# to where the audio really starts (frame number x block size, so exact to the sample). Without a seek table the
# average bitrate is still used, but the shown time becomes the real one.
#
# Frames are dropped whole and never changed. For Morph PC a FLAC header goes in front of the first frame, with the
# number of samples left, so its decoder knows the length of what it plays (other players get the frames as before).

# Parse the metadata of a FLAC stream: { rate, channels, bps, total, minBlock, maxBlock, streaminfo, audioOffset,
# points => [[sample, offset], ...] }, or undef when the metadata is not all in $data.
sub _flacSeekInfo {
	my ($data) = @_;

	return unless defined $data && length($data) >= 42 && substr($data, 0, 4) eq 'fLaC';

	my $pos = 4;
	my (%info, @points);

	while (1) {
		return if $pos + 4 > length $data;
		my $head = ord(substr($data, $pos, 1));
		my $len = unpack('N', "\0" . substr($data, $pos + 1, 3));
		return if $pos + 4 + $len > length $data;
		my $block = substr($data, $pos + 4, $len);

		if (($head & 0x7f) == 0 && $len >= 34) {
			@info{qw(minBlock maxBlock)} = unpack('nn', $block);
			# 20 bits sample rate, 3 bits channels - 1, 5 bits bits per sample - 1, 36 bits total samples
			my ($hi, $lo) = unpack('NN', substr($block, 10, 8));
			$info{rate}       = $hi >> 12;
			$info{channels}   = (($hi >> 9) & 0x07) + 1;
			$info{bps}        = (($hi >> 4) & 0x1f) + 1;
			$info{total}      = ($hi & 0x0f) * 4294967296 + $lo;
			$info{streaminfo} = substr($block, 0, 34);
		}
		elsif (($head & 0x7f) == 3) {
			for (my $k = 0; $k + 18 <= $len; $k += 18) {
				my ($sh, $sl, $oh, $ol) = unpack('NNNN', substr($block, $k, 16));
				next if $sh == 0xffffffff && $sl == 0xffffffff;    # placeholder point
				push @points, [ $sh * 4294967296 + $sl, $oh * 4294967296 + $ol ];
			}
		}

		$pos += 4 + $len;
		last if $head & 0x80;
	}

	return unless $info{rate};

	$info{audioOffset} = $pos;
	$info{points} = [ sort { $a->[0] <=> $b->[0] } @points ];

	return \%info;
}

# The seek data for $newtime from the seek table: the last seek point at or before it, undef without a usable point.
sub _flacSeekData {
	my ($info, $newtime) = @_;

	my $target = int($newtime * $info->{rate});
	return if $info->{total} && $target >= $info->{total};

	my $point;
	for my $p (@{ $info->{points} || [] }) {
		last if $p->[0] > $target;
		$point = $p;
	}

	return unless $point;

	return {
		sourceStreamOffset => $info->{audioOffset} + $point->[1],
		timeOffset         => $point->[0] / $info->{rate},
	};
}

# CRC-8 of a FLAC frame header (polynomial 0x07)
my @CRC8 = map {
	my $c = $_;
	$c = ($c & 0x80) ? (($c << 1) ^ 0x07) & 0xff : ($c << 1) & 0xff for 1..8;
	$c;
} 0..255;

sub _crc8 {
	my $crc = 0;
	$crc = $CRC8[$crc ^ $_] for unpack('C*', $_[0]);
	return $crc;
}

my @FLAC_RATES = (0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000);
my @FLAC_BITS  = (0, 8, 12, 0, 16, 20, 24, 32);

# The frame header at $pos of $$buf: { sample, block, length }, 0 if it is not a frame header of this stream, undef
# if more bytes are needed to tell.
sub _flacFrameAt {
	my ($info, $buf, $pos) = @_;

	return if $pos + 16 > length $$buf;

	my @b = unpack('C16', substr($$buf, $pos, 16));
	return 0 unless $b[0] == 0xff && ($b[1] & 0xfe) == 0xf8;

	my ($blockCode, $rateCode, $chanCode, $bitsCode) = ($b[2] >> 4, $b[2] & 0x0f, $b[3] >> 4, ($b[3] >> 1) & 0x07);
	return 0 if !$blockCode || $rateCode == 15 || $chanCode > 10 || $bitsCode == 3 || $bitsCode == 7 || ($b[3] & 1);
	return 0 if $rateCode && $rateCode < 12 && $FLAC_RATES[$rateCode] != $info->{rate};
	return 0 if $bitsCode && $FLAC_BITS[$bitsCode] != $info->{bps};

	# frame (fixed block size) or sample (variable block size) number, coded like UTF-8 in 1 to 7 bytes
	my $at = 4;
	my $first = $b[$at++];
	my ($number, $extra);
	if    ($first < 0x80) { ($number, $extra) = ($first, 0) }
	elsif ($first < 0xc0) { return 0 }
	elsif ($first < 0xe0) { ($number, $extra) = ($first & 0x1f, 1) }
	elsif ($first < 0xf0) { ($number, $extra) = ($first & 0x0f, 2) }
	elsif ($first < 0xf8) { ($number, $extra) = ($first & 0x07, 3) }
	elsif ($first < 0xfc) { ($number, $extra) = ($first & 0x03, 4) }
	elsif ($first < 0xfe) { ($number, $extra) = ($first & 0x01, 5) }
	elsif ($first == 0xfe) { ($number, $extra) = (0, 6) }
	else  { return 0 }
	for (1..$extra) {
		my $c = $b[$at++];
		return 0 unless ($c & 0xc0) == 0x80;
		$number = $number * 64 + ($c & 0x3f);
	}

	my $block;
	if    ($blockCode == 1) { $block = 192 }
	elsif ($blockCode <= 5) { $block = 576 << ($blockCode - 2) }
	elsif ($blockCode == 6) { $block = $b[$at++] + 1 }
	elsif ($blockCode == 7) { $block = $b[$at] * 256 + $b[$at + 1] + 1; $at += 2 }
	else                    { $block = 256 << ($blockCode - 8) }

	if    ($rateCode == 12) { $at += 1 }
	elsif ($rateCode == 13 || $rateCode == 14) { $at += 2 }

	return 0 if $at >= 16 || _crc8(substr($$buf, $pos, $at)) != $b[$at];

	my $fixedBlock = $info->{maxBlock} || $block;
	my $sample = ($b[1] & 1) ? $number : $number * $fixedBlock;

	return { sample => $sample, block => $block, length => $at + 1 };
}

# The STREAMINFO of the track with the samples left from $start, MD5 unknown: the header in front of a seek for Morph PC.
sub _flacHeader {
	my ($info, $start) = @_;

	my $si = $info->{streaminfo};
	my $left = $info->{total} > $start ? $info->{total} - $start : 0;
	my ($hi) = unpack('N', substr($si, 10, 4));
	$hi = ($hi & 0xfffffff0) | (int($left / 4294967296) & 0x0f);

	return 'fLaC' . pack('C', 0x80) . substr(pack('N', 34), 1)
		. substr($si, 0, 10) . pack('NN', $hi, $left % 4294967296) . ("\0" x 16);
}

# Drop whole frames from the start of the proxied stream up to the one holding the sample asked for. Returns the
# first sample kept once found (the bytes before it are gone from $$buf), undef while still looking.
sub _flacSkip {
	my ($state, $buf) = @_;

	my $info = $state->{info};
	my $pos = 0;

	while (1) {
		$pos = index($$buf, "\xff", $pos);
		last if $pos < 0;

		my $frame = _flacFrameAt($info, $buf, $pos);
		last unless defined $frame;

		# a frame of the stream: the first one (the stream starts on a frame) or exactly the one after the last
		if ($frame && (!defined $state->{next} || $frame->{sample} == $state->{next})) {
			if ($frame->{sample} + $frame->{block} > $state->{target}) {
				substr($$buf, 0, $pos, '');
				return $frame->{sample};
			}
			$state->{next} = $frame->{sample} + $frame->{block};
			$state->{since} = 0;
			$pos += $frame->{length};
			next;
		}

		$pos++;
	}

	# keep only what may still be the start of a frame header
	if (length $$buf > 15) {
		$state->{since} += length($$buf) - 15;
		substr($$buf, 0, length($$buf) - 15, '');
	}

	# no frame follows the last one for 1 MiB: that one was not a frame, start again from the next frame found
	if ($state->{since} > 1 << 20) {
		delete $state->{next};
		$state->{since} = 0;
	}

	return;
}

our $SKIP_BYTES   = 8 << 20;
our $SKIP_SECONDS = 0.2;

sub sysread {
	my $self = $_[0];
	my $chunkSize = $_[2];

	# Lyrion reads the HTTP status line and headers with sysreadline, and for an https stream that read comes here
	# too (IO::Socket::SSL ties the handle to this sysread). Frames are looked for only in the body, once parseHeaders
	# has run: before 99.1.3 the status line was dropped with the bytes before the frame, Lyrion got "fLaC..." as the
	# response code and stopped the track at every seek.
	return $self->SUPER::sysread($_[1], $chunkSize) unless ${*$self}{_flacBody};

	# what was found while skipping and did not fit the last read
	if (defined ${*$self}{_flacOut}) {
		$_[1] = substr(${*$self}{_flacOut}, 0, $chunkSize, '');
		delete ${*$self}{_flacOut} unless length ${*$self}{_flacOut};
		return length $_[1];
	}

	unless (exists ${*$self}{_flacSkip}) {
		my $song = ${*$self}{song};
		my $seekdata = $song && $song->seekdata;
		my $info = $song && $song->pluginData('flacSeek');
		${*$self}{_flacSkip} = $seekdata && defined $seekdata->{flacTarget} && $info && $info->{streaminfo}
			? { info => $info, target => $seekdata->{flacTarget}, buf => '', drop => ${*$self}{_flacDrop} || 0 }
			: undef;
	}

	my $state = ${*$self}{_flacSkip};
	return $self->SUPER::sysread($_[1], $chunkSize) unless $state;

	# Everything the server has already sent is read here in one go. Lyrion asks again only 0.4 s after an EINTR, for
	# 32 kB at most (Slim::Web::HTTP, RETRY_TIME): one read per call skipped about 40 kB/s, and a seek in a 24/48
	# track (700 kB to the asked frame) stayed silent for more than 15 s. The loop stops when nothing more is there
	# (then EINTR, Lyrion comes back), after $SKIP_BYTES bytes or $SKIP_SECONDS seconds, so the server is never held.
	my ($sample, $got) = (undef, 0);
	my $started = Time::HiRes::time();
	while (1) {
		my $read = $self->SUPER::sysread(my $data, $chunkSize > 65536 ? $chunkSize : 65536);
		if (!defined $read) {
			my $err = $!;
			$_[1] = '';
			# nothing more for now: come back later (an error of the connection stays an error)
			$! = ($err == EWOULDBLOCK || $err == EINTR) ? EINTR : $err;
			return undef;
		}
		if (!$read) {
			# the end of the stream came before the frame: nothing to play
			$log->warn("FLAC seek: stream ended before sample $state->{target}");
			${*$self}{_flacSkip} = undef;
			$_[1] = '';
			return 0;
		}
		$got += $read;

		# the server sent more than the range asked for (see parseHeaders): drop the bytes before the seek point
		if ($state->{drop}) {
			my $n = $state->{drop} < length $data ? $state->{drop} : length $data;
			substr($data, 0, $n, '');
			$state->{drop} -= $n;
		}

		if (length $data) {
			$state->{buf} .= $data;
			$sample = _flacSkip($state, \$state->{buf});
			last if defined $sample;
		}

		if ($got >= $SKIP_BYTES || Time::HiRes::time() - $started >= $SKIP_SECONDS) {
			$_[1] = '';
			$! = EINTR;
			return undef;
		}
	}

	my $out = $state->{buf};
	${*$self}{_flacSkip} = undef;

	my $info = $state->{info};
	my $time = $sample / $info->{rate};
	my $song = ${*$self}{song};
	my $client = ${*$self}{client};

	main::INFOLOG && $log->is_info && $log->info(sprintf("FLAC seek: asked %.3f s, audio from %.3f s", $state->{target} / $info->{rate}, $time));

	# the time Lyrion shows is where the audio really starts
	$song->seekdata->{timeOffset} = $time if $song->seekdata;
	$song->startOffset($time);
	$client->master->remoteStreamStartTime(Time::HiRes::time() - $time) if $client;

	$out = _flacHeader($info, $sample) . $out if $client && ($client->model // '') eq 'morphpc';

	$_[1] = substr($out, 0, $chunkSize, '');
	${*$self}{_flacOut} = $out if length $out;
	return length $_[1];
}

sub scanUrl {
	my ($class, $url, $args) = @_;
	$args->{cb}->( $args->{song}->currentTrack() );
}

sub getFormatForURL {
	my ($class, $url) = @_;

	my ($id, $type) = $class->crackUrl($url);

	if ($type =~ /^(flac|mp3)$/) {
		$type =~ s/flac/flc/;
		return $type;
	}

	my $info = Plugins::Qobuz::API->getCachedFileInfo($id || $url);

	return $info->{mime_type} =~ /flac/ ? 'flc' : 'mp3' if $info && $info->{mime_type};

	# fall back to whatever the user can play
	return Plugins::Qobuz::API::Common->getStreamingFormat();
}

sub explodePlaylist {
	my ( $class, $client, $url, $cb ) = @_;

	my ($type, $id) = $url =~ PAGE_URL_REGEXP;
	($type, $id) = $url =~ /^qobuz:(\w+):(\w+)$/ if !($type && $id);

	if ($type && $id) {
		if ($type eq 'track') {
			$url = "qobuz://$id." . Plugins::Qobuz::API::Common->getStreamingFormat($url);
		}
		else {
			$url = "qobuz://$type:$id.qbz";
		}
	}

	if ( $url =~ m{^qobuz://(playlist|album)?:?([0-9a-z]+)\.qbz}i ) {
		my $type = $1;
		my $id = $2;

		my $getter = $type eq 'album' ? 'getAlbum' : 'getPlaylistTracks';

		Plugins::Qobuz::Plugin::getAPIHandler($client)->$getter(sub {
			my $response = shift || [];

			my $uris = [];

			if ($response && ref $response eq 'HASH' && $response->{tracks} && ref $response->{tracks} eq 'HASH') {
				$uris = {
					items => [
						map {
							Plugins::Qobuz::Plugin::_trackItem($client, $_);
						} @{$response->{tracks}->{items}}
					]
				};
			}

			$cb->($uris);
		}, $id);
	}
	else {
		$cb->([$url])
	}
}

# Optionally override replaygain to use the supplied gain value
sub trackGain {
	my ( $class, $client, $url ) = @_;

	main::INFOLOG && $log->info("Url: $url");

 	my $rgmode = preferences('server')->client($client)->get('replayGainMode');

	if ( $rgmode == 0 ) {  # no replay gain
		return undef;
	}

	my $gain = 0;
	my $peak = 0;
	my $netGain = 0;
	my $album;

	my ($id) = $class->crackUrl($url);
	main::INFOLOG && $log->info("Id: $id");

	my $meta = $cache->get('trackInfo_' . $id);
	main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($meta));

	if (!$meta) {
		main::INFOLOG && $log->info("Get track info failed for url $url - id($id)");
	} else {
		my $rgType = "default";
		my $serverPrefs = preferences('server');

		if ($rgmode == 1   # track gain
			|| (  # ...OR not in the cached favorites
				!($album = $cache->get('album_with_tracks_' . $meta->{albumId}))
				&& (  # ...AND not in cached albums
					!($album = $cache->get('albumInfo_' . $meta->{albumId})))
				)
			|| !ref $album  # ...OR the track info was not populated from an album
			|| !defined $album->{replay_gain} ) {  #...OR album gain not specified
			if ($rgmode != 2) {  # default to 0 gain if using album gain, otherwise use the track gain
				$gain = $meta->{replay_gain} // $serverPrefs->client($client)->get('remoteReplayGain');
				$peak = $meta->{replay_peak} || 0;
				$rgType = "track";
			}
		} elsif ($rgmode == 2) {  # album gain
			$gain = $album->{replay_gain} || 0;
			$peak = $album->{replay_peak} || 0;
			$rgType = "album";
		} else {  # use smart gain
			my $prevMatch = Slim::Player::ReplayGain->trackAlbumMatch($client, -1);
			my $nextMatch = Slim::Player::ReplayGain->trackAlbumMatch($client, 1) if !$prevMatch;
			if ( ($prevMatch || $nextMatch) ) {  # smart gain says use album gain
				main::DEBUGLOG && $log->is_debug && $log->debug(Data::Dump::dump($album));
				$gain = $album->{replay_gain} || 0;
				$peak = $album->{replay_peak} || 0;
				$rgType = "album (smart)";
			} else {  # smart gain says track gain
				$gain = $meta->{replay_gain} // $serverPrefs->client($client)->get('remoteReplayGain');
				$peak = $meta->{replay_peak} || 0;
				$rgType = "track (smart)";
			}
			main::INFOLOG && $log->info("previous track match=$prevMatch : next track match=$nextMatch");
		}
		main::INFOLOG && $log->info("Using $rgType gain value of $gain : $peak for track: " . $meta->{title} );
	}

	$netGain = Slim::Player::ReplayGain::preventClipping($gain, $peak);
	main::INFOLOG && $log->info("Net replay gain: $netGain");
	return $netGain;
}

sub canDirectStreamSong {
	my ( $class, $client, $song ) = @_;

	return $class->SUPER::canDirectStreamSong($client, $song) if CAN_FLAC_SEEK;

	# We need to check with the base class (HTTP) to see if we
	# are synced or if the user has set mp3StreamingMethod
	return $class->SUPER::canDirectStream( $client, $song->streamUrl() );
}

# parseHeaders is used for proxied streaming
sub parseHeaders {
	my ( $self, @headers ) = @_;

	__PACKAGE__->parseDirectHeaders( $self->client, $self->url, @headers );

	# the headers have been read: what comes next is the body, where sysread may look for FLAC frames
	${*$self}{_flacBody} = 1;

	# a seek asks for a range from a frame; a server that ignores it (200, or a range from elsewhere) sends the bytes
	# before it too, and sysread drops them, so the frames are still looked for from the seek point
	my $song = ${*$self}{song};
	my $seekdata = $song && $song->seekdata;
	if ($seekdata && defined $seekdata->{flacTarget} && (my $asked = $seekdata->{sourceStreamOffset})) {
		my ($first) = map { /^Content-Range:\s*bytes\s*(\d+)-/i ? $1 : () } @headers;
		$first //= 0;
		if ($first < $asked) {
			${*$self}{_flacDrop} = $asked - $first;
			$log->warn("FLAC seek: range from byte $asked asked, the server sends from byte $first");
		}
	}

	return $self->SUPER::parseHeaders( @headers );
}

sub parseDirectHeaders {
	my $class   = shift;
	my $client  = shift || return;
	my $url     = shift;
	my @headers = @_;

	# May get a track object
	if ( blessed($url) ) {
		$url = $url->url;
	}

	my $bitrate     = 750_000;
	my $contentType = 'flc';

	my ($length, $total);

	foreach my $header (@headers) {
		if ( $header =~ /^Content-Length:\s*(.*)/i ) {
			$length = $1;
		}
		# allows seeking in flac files, see getSeekData()
		elsif ( $header =~ /^Content-Range:.*\/+(.*)/i ) {
			$total = $1;
		}
		elsif ( $header =~ /^Content-Type:.*(?:mp3|mpeg)/i ) {
			$bitrate = MP3_BITRATE;
			$contentType = 'mp3';
		}
	}

	my $song = $client->streamingSong();

	# try to calculate exact bitrate so we can display correct progress
	my $meta = $class->getMetadataFor($client, $url);
	my $duration = $meta->{duration};
	my $offset = $song->seekdata() ? $song->seekdata()->{'timeOffset'} : 0;

	# sometimes we only get a 30s/mp3 sample
	if ($meta->{streamable} && $meta->{streamable} eq 'sample' && $contentType eq 'mp3') {
		$duration = 30;
	}

	$song->duration($duration);

	# the length of the whole file (Content-Range) goes with the whole duration, what is left (Content-Length) with
	# the time left: after a seek, the whole length over the time left gave a wrong bitrate for the next seek
	if ($total && $contentType eq 'flc') {
		$bitrate = $total*8 / $duration if $duration;
		$song->bitrate($bitrate) if $bitrate;
	}
	elsif ($length && $contentType eq 'flc') {
		$bitrate = $length*8 / ($duration - $offset) if $duration > $offset;
		$song->bitrate($bitrate) if $bitrate;
	}
	$length = $total if $total;

	if ($client) {
		$client->currentPlaylistUpdateTime( Time::HiRes::time() );
		Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
	}

	$song->track->setAttributes($meta);  # This change allows replay gain to be done by LMS

	Plugins::Qobuz::Reporting->startStreaming($client);

	# title, bitrate, metaint, redir, type, length, body
	return (undef, $bitrate, 0, undef, $contentType, $length, undef);
}

sub getMetadataFor {
	my ( $class, $client, $url ) = @_;

	my ($id) = $class->crackUrl($url);
	$id ||= $url;

	my $meta;

	# grab metadata from backend if needed, otherwise use cached values
	if ($id && $client && $client->master->pluginData('fetchingMeta')) {
		Slim::Control::Request::notifyFromArray( $client, [ 'newmetadata' ] );
		$meta = Plugins::Qobuz::API->getCachedFileInfo($id);
	}
	elsif ($id) {
		$client->master->pluginData( fetchingMeta => 1 ) if $client;

		$meta = Plugins::Qobuz::Plugin::getAPIHandler($client)->getTrackInfo(sub {
			$client->master->pluginData( fetchingMeta => 0 ) if $client;
		}, $id);
	}

	return unless defined wantarray;  # caller only wants to refresh the cache (if needed)

	$meta ||= {};
	if ($meta->{composer} =~ /^\s*various\s*composers\s*$/i) {
		delete $meta->{composer};
		delete $meta->{work};
	}
	if ($meta->{mime_type} && $meta->{mime_type} =~ /(fla?c|mp)/) {
		$meta->{type} = $meta->{mime_type} =~ /fla?c/ ? 'flc' : 'mp3';
	}
	$meta->{type} ||= $class->getFormatForURL($url);
	$meta->{ct} = $meta->{type};
	$meta->{bitrate} = $meta->{type} eq 'mp3' ? MP3_BITRATE : 750_000;

	if ($client && $client->playingSong && $client->playingSong->track->url eq $url) {
		$meta->{bitrate} = $client->playingSong->bitrate if $client->playingSong->bitrate;
		if ( my $track = $client->playingSong->currentTrack) {
			$meta->{samplerate} = $track->samplerate if $track->samplerate;
			$meta->{samplesize} = $track->samplesize if $track->samplesize;
		} else {
			$meta->{samplerate} = $client->playingSong->samplerate if $client->playingSong->samplerate;
			$meta->{samplesize} = $client->playingSong->samplesize if $client->playingSong->samplesize;
		}
	}

	$meta->{bitrate} = sprintf("%.0f" . Slim::Utils::Strings::string('KBPS'), $meta->{bitrate}/1000);

	if ($meta->{composer} && $prefs->get('showComposerWithArtist') && $meta->{artist} !~ /$meta->{composer}/) {
		$meta->{artist} .= ', ' . $meta->{composer};
	}

	if ($meta->{cover} && ref $meta->{cover}) {
		$meta->{cover} = Plugins::Qobuz::API::Common->getImageFromImagesHash($meta->{cover});
	}

	if ($meta->{version} && $prefs->get('appendVersionToTitle') && $meta->{version} ne $meta->{albumVersion}) {
		$meta->{title} .= " ($meta->{version})";
	}


	# user pref is for enhanced classical music display, and we have a classical release (this is where playlist track titles is set up)
	if ( isClassique($meta) ) {
		# if the title doesn't already contain the work text
		if ( $meta->{work} && index($meta->{title},$meta->{work}) == -1 ) {
			# remove composer name from track title
			if ( $meta->{composer} ) {
				# full name
				$meta->{title} =~ s/\Q$meta->{composer}\E:\s*//;
				# surname only
				my $composerSurname = (split " ", $meta->{composer})[-1];
				$meta->{title} =~ s/\Q$composerSurname\E:\s*//;
			}

			my $simpleWork = Slim::Utils::Text::ignoreCaseArticles(unidecode($meta->{work}), 1);
			$simpleWork =~ s/\W//g;
			my $simpleTitle = Slim::Utils::Text::ignoreCaseArticles(unidecode($meta->{title}), 1);
			$simpleTitle =~ s/\W//g;
			if ( $simpleWork ne $simpleTitle ) {
				$meta->{title} =  $meta->{work} . string('COLON') . ' ' . $meta->{title};
			}
		}

		# Prepend composer surname to title unless it's at the beginning of the work/title (code above only strips out composer+COLON
		# and tracks exist where the composer name in the body of the title - we should still prepend composer to these.
		if ( $meta->{composer} ) {
			my $composerSurname = (split " ", $meta->{composer})[-1];
			if ( !($meta->{title} =~ /^\Q$meta->{composer}\E/ || $meta->{title} =~ /^\Q$composerSurname\E/) ) {
				$meta->{title} =  $composerSurname . string('COLON') . ' ' . $meta->{title};
			}
		}
	}

	if ( $prefs->get('parentalWarning') && $meta->{parental_warning} ) {
		$meta->{title} .= ' [E]';
	}

	if ( $prefs->get('showDiscs') ) {
		$meta->{album} = Slim::Music::Info::addDiscNumberToAlbumTitle($meta->{album},$meta->{media_number},$meta->{media_count});
	}

	# When the user is not browsing via album, genre is a map, not a simple string. Check for this and correct it.
	if ( ref $meta->{genre} ne "" ) {
		$meta->{genre} = $meta->{genre}->{name};
	}

	$meta->{tracknum} = $meta->{track_number};
	return $meta;
}

sub getIcon {
	my ($class, $url) = @_;

	my ($type, $id) = $url =~ /^qobuz:(\w+):(\w+)$/;

	if ($type && $type eq 'album') {
		my $meta = $cache->get('albumInfo_' . $id) || {};
		return $meta->{image} if $meta->{image};
	}

	($id) = $class->crackUrl($url) unless $type && $id;
	my $meta = $cache->get('trackInfo_' . $id) || {};

	return Plugins::Qobuz::API::Common->getImageFromImagesHash($meta->{cover});
}

# Reading the FLAC header of a stream must never hang (the CDN sometimes sends a few bytes of a file and closes):
# - $HEADER_TIMEOUT: seconds for the connection and for each read of the HTTP client;
# - $HEADER_DEADLINE: seconds for the whole header check, whatever happens.
# When the header can't be read, the same track is asked again in the next lower quality; when no quality works,
# getNextTrack fails cleanly and Lyrion goes on with the next track. Package variables, so tests can shorten them.
our $HEADER_TIMEOUT  = 10;
our $HEADER_DEADLINE = 15;
my @FALLBACK_FORMATS = (QOBUZ_STREAMING_FLAC_HIRES2, QOBUZ_STREAMING_FLAC_HIRES, QOBUZ_STREAMING_FLAC, QOBUZ_STREAMING_MP3);

# Lyrion asks this before opening the stream: a .flac track that had to fall back to mp3 must be played as mp3
sub formatOverride {
	my ($class, $song) = @_;
	return 'mp3' if $song->pluginData('fallbackMp3');
	return Slim::Music::Info::contentType($song->currentTrack);
}

sub getNextTrack {
	my ($class, $song, $successCb, $errorCb) = @_;

	my $url = $song->currentTrack()->url;

	# Get next track
	my ($id, $format) = $class->crackUrl($url);
	$song->pluginData(fallbackMp3 => 0);
	$song->pluginData(flacSeek => undef);

	$class->_getStream($song, $id, $format, undef, $successCb, $errorCb);
}

# $formatId: undef for the format from the settings, or the lower format to try after a broken stream
sub _getStream {
	my ($class, $song, $id, $format, $formatId, $successCb, $errorCb) = @_;

	my $api = Plugins::Qobuz::Plugin::getAPIHandler($song->master);

	$api->getFileInfo(sub {
		my $streamData = shift;

		if ($streamData && ref $streamData) {
			my $isMp3 = ($streamData->{mime_type} || '') =~ /mpeg|mp3/i || ($formatId && $formatId == QOBUZ_STREAMING_MP3);

			$song->pluginData(mime => $streamData->{mime_type});

			$song->pluginData(samplesize => $streamData->{bit_depth});
			$song->pluginData(samplerate => $streamData->{sampling_rate});

			# what Qobuz really gives (may be lower than what was asked for)
			my $gotFormat = $streamData->{format_id} || $formatId;

			$api->getFileUrl(sub {
				my $streamUrl = shift;
				$song->streamUrl($streamUrl);

				my $successCb = sub {
					$class->_keepUrlFresh($song, $id, $format, $gotFormat);
					$successCb->(@_);
				};

				if ($formatId && $isMp3 && $format =~ /fla?c/i) {
					# a .flac track played as mp3, see formatOverride
					$song->pluginData(fallbackMp3 => 1);
					$song->bitrate(MP3_BITRATE);
				}

				if (CAN_FLAC_SEEK && $format =~ /fla?c/i && !$isMp3 && $streamUrl && !ref $streamUrl) {
					$class->_readFlacHeader($song, $successCb, sub {
						my $error = shift;

						# don't keep the broken link: next time Qobuz is asked for a new one
						my $failed = $gotFormat || $formatId || $prefs->get('preferredFormat');
						$cache->remove("trackUrl_${id}_$failed") if $failed;
						$cache->remove("trackUrl_${id}_$formatId") if $formatId;

						my ($lower) = grep { $_ < ($failed || 0) } @FALLBACK_FORMATS;

						if ($lower) {
							$log->warn("Track $id: no FLAC header in format $failed ($error), trying format $lower");
							$class->_getStream($song, $id, $format, $lower, $successCb, $errorCb);
						}
						else {
							$log->error("Track $id: no FLAC header in format $failed ($error), giving up");
							$errorCb->('PROBLEM_OPENING_REMOTE_URL', 'Qobuz');
						}
					});
				}
				else {
					$successCb->();
				}
			}, $id, $format, $song->master, $formatId);
			return;
		}

		$errorCb->('Failed to get next track', 'Qobuz');
	}, $id, $format, undef, undef, $formatId);
}

# The signed CDN link of a track works for one hour ("etsp", seconds since 1970, then "410 Gone"). Lyrion asks it
# again only to seek, with the link it got in getNextTrack: a seek more than an hour later (a long pause, a long
# work) stopped the track. While the track is the one playing or streaming, a new link is asked for, in the same
# Qobuz format (the seek table read in getNextTrack belongs to that file), $URL_REFRESH seconds before the old one ends.
our $URL_REFRESH = 300;
our $URL_RETRY   = 60;

sub _urlExpiry {
	my ($url) = @_;
	my ($etsp) = ($url // '') =~ /[?&]etsp=(\d+)/;
	return $etsp;
}

sub _keepUrlFresh {
	my ($class, $song, $id, $format, $formatId, $at) = @_;

	Slim::Utils::Timers::killTimers($song, \&_refreshUrl);

	unless ($at) {
		my $expiry = _urlExpiry($song->streamUrl) || return;
		$at = $expiry - $URL_REFRESH;
		$at = Time::HiRes::time() + $URL_RETRY if $at < Time::HiRes::time() + $URL_RETRY;
	}

	Slim::Utils::Timers::setTimer($song, $at, \&_refreshUrl, $class, $id, $format, $formatId);
}

sub _refreshUrl {
	my ($song, $class, $id, $format, $formatId) = @_;

	my $client = $song->master || return;
	return unless grep { $_ && $_ == $song } ($client->playingSong, $client->streamingSong);

	# the link in the cache is the old one
	$cache->remove("trackUrl_${id}_$formatId") if $formatId;

	Plugins::Qobuz::Plugin::getAPIHandler($client)->getFileUrl(sub {
		my $url = shift;

		if ($url && !ref $url && $url ne ($song->streamUrl // '')) {
			main::INFOLOG && $log->is_info && $log->info("Track $id: new link, the old one ends at " . (_urlExpiry($song->streamUrl) // '?'));
			$song->streamUrl($url);
			$class->_keepUrlFresh($song, $id, $format, $formatId);
		}
		else {
			$log->warn("Track $id: no new link from Qobuz, trying again in $URL_RETRY s");
			$class->_keepUrlFresh($song, $id, $format, $formatId, Time::HiRes::time() + $URL_RETRY);
		}
	}, $id, $format, $client, $formatId);
}

# Read the FLAC header of the stream: calls $successCb once the header has been read, $failCb->($error) when it
# can't be (error, server closing early or never answering), exactly once and within $HEADER_DEADLINE seconds.
sub _readFlacHeader {
	my ($class, $song, $successCb, $failCb) = @_;

	my $streamUrl = $song->streamUrl;
	main::INFOLOG && $log->is_info && $log->info("Getting flac header information for: " . _maskUrl($streamUrl));

	my $http = Slim::Networking::Async::HTTP->new;
	my $done = 0;
	my $bytes = 0;
	my $head = '';
	my $deadline;

	my $finish = sub {
		my ($error) = @_;
		return if $done++;

		Slim::Utils::Timers::killTimers($http, $deadline);

		if ($error) {
			# stop listening to the server, if it is still connected
			if (my $socket = $http->socket) {
				Slim::Networking::Select::removeRead($socket);
				Slim::Networking::Select::removeError($socket);
				Slim::Networking::Select::removeWrite($socket);
			}
			$http->disconnect;
			$failCb->($error);
		}
		else {
			# the seek table, for getSeekData (undef if the metadata is longer than what was read)
			$song->pluginData(flacSeek => _flacSeekInfo($head));
			$successCb->();
		}
	};

	$deadline = sub { $finish->("no header after $HEADER_DEADLINE s ($bytes bytes)") };
	Slim::Utils::Timers::setTimer($http, Time::HiRes::time() + $HEADER_DEADLINE, $deadline);

	$http->send_request( {
		request     => HTTP::Request->new( GET => $streamUrl ),
		Timeout     => $HEADER_TIMEOUT,
		onStream    => sub {
			my ($self, $dataref, @pt) = @_;
			return 0 if $done;
			$bytes += length($$dataref // '');
			$head .= $$dataref if defined $$dataref && length $head < 65536;
			return Slim::Utils::Scanner::Remote::parseFlacHeader($self, $dataref, @pt);
		},
		# the body ended (server closed, or no more data for a while) before the header could be read
		onBody      => sub { $finish->("stream ended after $bytes bytes") },
		onError     => sub {
			my ($self, $error) = @_;
			$finish->($error || 'error');
		},
		passthrough => [ $song->track, { cb => sub { $finish->() } }, $streamUrl ],
	} );
}

# signed CDN links must not end up in the logs
sub _maskUrl {
	my $url = shift // '';
	$url =~ s/\?.*$/?.../;
	return $url;
}

sub crackUrl {
	my ($class, $url) = @_;

	return unless $url;

	my ($id, $format) = $url =~ m{^qobuz://(.+?)\.(mp3|flac)$};

	# compatibility with old urls without extension
	($id) = $url =~ m{^qobuz://([^\.]+)$} unless $id;
	($id) = $url =~ m{^https?://.*?eid=(\d+)} unless $id;

	return ($id, $format || Plugins::Qobuz::API::Common->getStreamingFormat($url));
}

sub audioScrobblerSource {
	# Scrobble as 'chosen by user' content
	return 'P';
}

1;
