package Finti;

# Finti per caricare il plugin Qobuz fuori da Lyrion: tutti i moduli Slim::* (tranne Slim::Utils::Versions) e i
# moduli in C che sul PC mancano diventano pacchetti che accettano qualunque chiamata. Cache, preferenze, registri e
# stringhe hanno una versione minima che funziona davvero (la cache in memoria serve alle prove sulla cache).

use strict;
no strict 'refs';

our %PREFS;            # valori delle preferenze lette dal plugin
our %CACHE;            # la cache in memoria: chiave => valore
our @CACHE_SET;        # ogni set: [chiave, scadenza]

my %VERI = map { $_ => 1 } qw(Slim/Utils/Versions.pm);
my $LYRION;

sub import {
	my ($class, $lyrion) = @_;
	$LYRION = $lyrion;
	unshift @INC, \&_cerca;
}

sub _sorgente {
	my $pkg = shift;
	return "package $pkg; our \$VERSION = 99; our \$AUTOLOAD; sub import { Finti::esporta(scalar caller, \@_) }"
	     . " sub AUTOLOAD { my \$n = \$AUTOLOAD; return if \$n =~ /DESTROY\$/; return Finti::Oggetto->new } 1;\n";
}

sub _cerca {
	my (undef, $file) = @_;
	return if $VERI{$file};
	my $pkg = $file =~ s/\.pm$//r =~ s{/}{::}gr;

	my $finto = $file =~ m{^Slim/} || $file =~ m{^(?:DBD/|DBI\.pm|YAML/XS|EV\.pm|Audio/Scan|Image/Scale|Digest/SHA1)};
	return unless $finto;

	my $src = _sorgente($pkg);
	open my $fh, '<', \$src;
	return $fh;
}

# le funzioni che i moduli di Lyrion esportano, in versione minima
sub esporta {
	my ($dest, $pkg, @nomi) = @_;
	my %f = (
		logger      => sub { Finti::Log->new },
		preferences => sub { Finti::Prefs->new($_[0]) },
		string      => sub { join(' ', @_) },
		cstring     => sub { shift; join(' ', @_) },
		msg         => sub {},
		errorMsg    => sub {},
	);
	for my $n (keys %f) {
		*{"${dest}::$n"} = $f{$n} unless defined &{"${dest}::$n"};
	}
}

package Finti::Oggetto;
our $AUTOLOAD;
sub new { bless {}, shift }
sub AUTOLOAD { return if $AUTOLOAD =~ /DESTROY$/; return $_[0] }

package Finti::Log;
sub new { bless {}, shift }
sub is_info { 0 } sub is_debug { 0 } sub is_warn { 0 }
sub info {} sub debug {} sub warn {} sub error {} sub fatal {}

package Finti::Prefs;
sub new { bless { ns => $_[1] }, $_[0] }
sub get { $Finti::PREFS{$_[1]} }
sub set { $Finti::PREFS{$_[1]} = $_[2] }
sub init {} sub migrate {} sub setChange {} sub setValidate {} sub client { $_[0] }

# Slim::Utils::Cache in memoria
package Slim::Utils::Cache;
$INC{'Slim/Utils/Cache.pm'} = __FILE__;
sub new { bless {}, shift }
sub get { $Finti::CACHE{$_[1]} }
sub set { push @Finti::CACHE_SET, [ $_[1], $_[3] ]; $Finti::CACHE{$_[1]} = $_[2] }
sub remove { delete $Finti::CACHE{$_[1]} }

# JSON::XS con JSON::PP
package JSON::XS;
$INC{'JSON/XS.pm'} = __FILE__;
require JSON::PP;
our $VERSION = '2.34';
sub true { JSON::PP::true() } sub false { JSON::PP::false() }
sub encode_json { JSON::PP::encode_json(@_) } sub decode_json { JSON::PP::decode_json(@_) }
sub new { JSON::PP->new }
sub import { my $d = caller; no strict 'refs'; *{"${d}::$_"} = \&{"JSON::XS::$_"} for grep { /^(?:en|de)code_json$/ } @_[1..$#_] }

package Slim::Utils::Log;
$INC{'Slim/Utils/Log.pm'} = __FILE__;
sub import { Finti::esporta(scalar caller) }
sub addLogCategory { Finti::Log->new }
sub logger { Finti::Log->new }

package Slim::Utils::Prefs;
$INC{'Slim/Utils/Prefs.pm'} = __FILE__;
sub import { Finti::esporta(scalar caller) }
sub preferences { Finti::Prefs->new($_[0]) }

package Slim::Utils::Strings;
$INC{'Slim/Utils/Strings.pm'} = __FILE__;
sub import { Finti::esporta(scalar caller) }
sub string { join(' ', @_) }
sub cstring { shift; join(' ', @_) }

1;
