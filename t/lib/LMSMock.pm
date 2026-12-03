package LMSMock;

# Just enough of Lyrion Music Server to load the Qobuz plugin outside of it and run its code.
#
# - Every Slim::* module that is not defined here becomes a stub that accepts any call.
# - Cache, preferences, logging and strings have small working versions.
# - Slim::Networking::SimpleAsyncHTTP is a fake Qobuz: requests are answered at once by the handlers registered
#   with LMSMock::qobuz(endpoint => sub { my ($params) = @_; return ($httpCode, $data) }), and every request is
#   recorded in @LMSMock::REQUESTS as { endpoint => ..., params => { ... }, url => ... }.
#
# Usage: perl -I t/lib t/xyz.t, with LMS_SERVER pointing at a Lyrion "server" folder (for its CPAN modules, eg.
# URI::Escape, Exporter::Lite, Tie::RegexpHash); see t/README.

use strict;
no strict 'refs';

use FindBin;
use File::Spec;

our %PREFS;
our %CLIENT_PREFS;
our %CACHE;
our @REQUESTS;
our %HANDLERS;
our @LOG;

# files loaded from Lyrion itself instead of a stub (a test may add more, before loading the plugin)
our %REAL = map { $_ => 1 } qw(Slim/Utils/Versions.pm Slim/Utils/Errno.pm);

sub import {
	my $server = $ENV{LMS_SERVER} or die "Please set LMS_SERVER to the folder of Lyrion's server (with slimserver.pl)\n";
	# the plugin's own files: Plugins/Qobuz/X.pm is X.pm in the plugin's folder (the parent of t/)
	my $root = File::Spec->catdir($FindBin::Bin, '..');
	unshift @INC, sub {
		my (undef, $file) = @_;
		my ($rel) = $file =~ m{^Plugins/Qobuz/(.+)$} or return;
		open my $fh, '<', File::Spec->catfile($root, $rel) or return;
		$INC{$file} = File::Spec->catfile($root, $rel);
		return $fh;
	};

	unshift @INC, \&_stub;
	push @INC, "$server/CPAN", "$server/lib", $server;
}

sub _stubSource {
	my $pkg = shift;
	return "package $pkg; our \$VERSION = 99; our \$AUTOLOAD; sub import { LMSMock::export(scalar caller) }"
	     . " sub AUTOLOAD { my \$n = \$AUTOLOAD; return if \$n =~ /DESTROY\$/; return LMSMock::Any->new } 1;\n";
}

sub _stub {
	my (undef, $file) = @_;
	return if $REAL{$file};
	return unless $file =~ m{^Slim/} || $file =~ m{^(?:DBD/|DBI\.pm|YAML/XS|EV\.pm|Audio/Scan|Image/Scale|Digest/SHA1)};

	my $src = _stubSource($file =~ s/\.pm$//r =~ s{/}{::}gr);
	open my $fh, '<', \$src;
	return $fh;
}

sub export {
	my ($dest) = @_;
	my %f = (
		logger      => sub { LMSMock::Log->new },
		preferences => sub { LMSMock::Prefs->new($_[0]) },
		string      => sub { join(' ', @_) },
		cstring     => sub { shift; join(' ', @_) },
		logBacktrace => sub {},
		logError    => sub {},
		logWarning  => sub {},
	);
	for my $n (keys %f) {
		*{"${dest}::$n"} = $f{$n} unless defined &{"${dest}::$n"};
	}
}

sub qobuz {
	my (%handlers) = @_;
	%HANDLERS = (%HANDLERS, %handlers);
}

sub reset {
	@REQUESTS = ();
	%HANDLERS = ();
	%CACHE = ();
	@LOG = ();
}

# the recorded requests to one endpoint
sub requests {
	my ($endpoint) = @_;
	return grep { $_->{endpoint} eq $endpoint } @REQUESTS;
}

package LMSMock::Any;
our $AUTOLOAD;
sub new { bless {}, shift }
sub AUTOLOAD { return if $AUTOLOAD =~ /DESTROY$/; return $_[0] }

package LMSMock::Log;
sub new { bless {}, shift }
sub is_info { 0 } sub is_debug { 0 } sub is_warn { 0 }
sub info {} sub debug {}
sub warn  { shift; push @LMSMock::LOG, join('', 'warn: ', @_) }
sub error { shift; push @LMSMock::LOG, join('', 'error: ', @_) }
sub fatal {}

package LMSMock::Prefs;
sub new { bless { ns => $_[1] }, $_[0] }
sub get { $LMSMock::PREFS{$_[1]} }
sub set { $LMSMock::PREFS{$_[1]} = $_[2] }
sub save {} sub init {} sub migrate {} sub setChange {} sub setValidate {}
sub client { LMSMock::ClientPrefs->new }

package LMSMock::ClientPrefs;
sub new { bless {}, shift }
sub get { $LMSMock::CLIENT_PREFS{$_[1]} }
sub set { $LMSMock::CLIENT_PREFS{$_[1]} = $_[2] }

package Slim::Utils::Cache;
$INC{'Slim/Utils/Cache.pm'} = __FILE__;
sub new { bless {}, shift }
sub get { $LMSMock::CACHE{$_[1]} }
sub set { $LMSMock::CACHE{$_[1]} = $_[2] }
sub remove { delete $LMSMock::CACHE{$_[1]} }

package Slim::Utils::Accessor;
$INC{'Slim/Utils/Accessor.pm'} = __FILE__;
sub new { bless {}, shift }
sub mk_accessor {
	my ($class, $type, @names) = @_;
	no strict 'refs';
	foreach my $n (@names) {
		*{"${class}::$n"} = sub { my $self = shift; $self->{$n} = shift if @_; $self->{$n} };
	}
}

package JSON::XS;
$INC{'JSON/XS.pm'} = __FILE__;
require JSON::PP;
our $VERSION = '2.34';
sub true { JSON::PP::true() } sub false { JSON::PP::false() }
sub encode_json { JSON::PP->new->canonical->encode($_[0]) } sub decode_json { JSON::PP::decode_json($_[0]) }
sub new { JSON::PP->new }
sub import { my $d = caller; no strict 'refs'; *{"${d}::$_"} = \&{"JSON::XS::$_"} for grep { /^(?:en|de)code_json$/ } @_[1..$#_] }

package Slim::Utils::Log;
$INC{'Slim/Utils/Log.pm'} = __FILE__;
sub import { LMSMock::export(scalar caller) }
sub addLogCategory { LMSMock::Log->new }
sub logger { LMSMock::Log->new }

package Slim::Utils::Prefs;
$INC{'Slim/Utils/Prefs.pm'} = __FILE__;
sub import { LMSMock::export(scalar caller) }
sub preferences { LMSMock::Prefs->new($_[0]) }

package Slim::Utils::Strings;
$INC{'Slim/Utils/Strings.pm'} = __FILE__;
sub import { LMSMock::export(scalar caller) }
sub string { join(' ', @_) }
sub cstring { shift; join(' ', @_) }

package Slim::Networking::SimpleAsyncHTTP;
$INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = __FILE__;
sub new { my ($class, $ok, $err, $opts) = @_; bless { ok => $ok, err => $err }, $class }
sub get {
	my ($self, $url) = @_;

	my ($endpoint, $query) = $url =~ m{/api\.json/0\.2/([^?]+)\?(.*)$};
	my %params = map { my ($k, $v) = split /=/, $_, 2; ($k => URI::Escape::uri_unescape($v // '')) } split /&/, $query // '';
	push @LMSMock::REQUESTS, { endpoint => $endpoint, params => \%params, url => $url };

	my $handler = $LMSMock::HANDLERS{$endpoint} || sub { (404, { status => 'error', code => 404, message => "no handler for $endpoint" }) };
	my ($code, $data) = $handler->(\%params);
	my $response = LMSMock::Response->new(ref $data ? JSON::XS::encode_json($data) : $data);

	if ($code >= 200 && $code < 300) {
		$self->{ok}->($response);
	}
	else {
		$self->{err}->($self, "$code " . (ref $data ? "error" : $data), $response);
	}
}

package LMSMock::Response;
sub new { bless { content => $_[1] }, $_[0] }
sub content { $_[0]->{content} }

# a CLI request, enough for the plugin's handlers
package LMSMock::Request;
sub new {
	my ($class, $path, $params, $client) = @_;
	bless { path => $path, params => $params || {}, client => $client, results => {}, status => 'new' }, $class;
}
sub client { $_[0]->{client} }
sub getParam { $_[0]->{params}->{$_[1]} }
sub _match {
	my ($self, $spec) = @_;
	for my $i (0..$#$spec) {
		return 0 unless grep { ($self->{path}->[$i] // '') eq $_ } @{ $spec->[$i] };
	}
	return 1;
}
sub isNotCommand { !$_[0]->_match($_[1]) }
sub isNotQuery   { !$_[0]->_match($_[1]) }
sub isCommand    { $_[0]->_match($_[1]) }
sub setStatusBadDispatch { $_[0]->{status} = 'baddispatch' }
sub setStatusProcessing  { $_[0]->{status} = 'processing' }
sub setStatusDone        { $_[0]->{status} = 'done' }
sub addResult { $_[0]->{results}->{$_[1]} = $_[2] }
sub addResultLoop { my ($self, $loop, $i, $k, $v) = @_; $self->{results}->{$loop}->[$i]->{$k} = $v }
sub results { $_[0]->{results} }
sub status { $_[0]->{status} }

# a player with a queue of URLs
package LMSMock::Client;
sub new { my ($class, @urls) = @_; bless { playlist => [ @urls ], data => {} }, $class }
sub id { 'aa:bb:cc:dd:ee:ff' }
sub master { $_[0] }
sub playlist { $_[0]->{playlist} }
sub pluginData { my ($self, $k, $v) = @_; $self->{data}->{$k} = $v if @_ > 2; $self->{data}->{$k} }

package Slim::Player::Playlist;
$INC{'Slim/Player/Playlist.pm'} = __FILE__;
sub playList { $_[0]->playlist }

1;
