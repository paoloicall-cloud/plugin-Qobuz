# Misura sul PC di una versione del plugin Qobuz nelle ricerche che fa Morph, senza telefono né Qobuz.
# Uso: perl misura-confronto.pl <slimserver di Lyrion 9.1.1> <cartella con Plugins/Qobuz> <nome> [ripetizioni]
#
# Qobuz è finto a livello di rete (Slim::Networking::SimpleAsyncHTTP): risponde subito con risultati sintetici della
# forma di catalog/search e artist/get, rispettando limit e offset. Tutto il resto è il codice vero del plugin:
# API::search, _get, pre-cache di album e brani, foto degli artisti, cache, menu (_albumItem, _trackItem...).
# XMLBrowser è imitato come in prova-ricerca.pl (index - j, quantity + j, taglio con offset e total).
# La decodifica JSON di Lyrion (JSON::XS, in C) è sostituita da una copia della struttura già decodificata
# (Storable::dclone), che costa più o meno come JSON::XS; la cache serializza con Storable come quella di Lyrion
# (DbCache), senza la scrittura su SQLite, di cui si contano i byte.
use strict; use warnings; use FindBin; use lib $FindBin::Bin;
my ($lyrion, $plugins, $nome, $giri);
BEGIN { ($lyrion, $plugins, $nome, $giri) = @ARGV; $giri ||= 30; }
use Finti;
BEGIN { push @INC, $plugins, "$lyrion/CPAN", "$lyrion/lib", $lyrion; }
package main;
use constant { SCANNER => 0, RESIZER => 0, ISWINDOWS => 0, ISMAC => 0, TRANSCODING => 0, PERFMON => 0, DEBUGLOG => 0,
               INFOLOG => 0, STATISTICS => 0, SB1SLIMP3SYNC => 0, WEBUI => 1, NOMYSB => 1, LOCALFILE => 0,
               NOBROWSECACHE => 0, SLIM_SERVICE => 0, NOUPNP => 1, ISACTIVEPERL => 0 };
BEGIN { $main::VERSION = "9.1.1"; require Slim::Utils::Versions; }
use Storable qw(nfreeze thaw dclone);
use Time::HiRes qw(time);
use List::Util qw(min max sum);
use JSON::PP ();

# --- cache come quella di Lyrion: serializzata ---------------------------------------------------------------
our ($BYTE_CACHE, $SET_CACHE) = (0, 0);
{
	no warnings 'redefine';
	*Slim::Utils::Cache::set = sub { my $v = ref $_[2] ? nfreeze($_[2]) : $_[2]; $BYTE_CACHE += length $v; $SET_CACHE++; $Finti::CACHE{$_[1]} = [ ref $_[2] ? 1 : 0, $v ] };
	*Slim::Utils::Cache::get = sub { my $e = $Finti::CACHE{$_[1]} or return; $e->[0] ? thaw($e->[1]) : $e->[1] };
}

# --- Qobuz finto a livello di rete ---------------------------------------------------------------------------
my $DISPONIBILI = 300;                 # risultati che «Qobuz» ha per il testo
our (@CHIAMATE, $BYTE_RETE);
my %DECODIFICATO;                      # contenuto => struttura

sub album_finto {
	my ($i) = @_;
	return { id => "al$i", title => "Album numero $i", version => ($i % 5 ? undef : 'Deluxe'), duration => 3600 + $i,
		tracks_count => 12, media_count => 1, maximum_bit_depth => 24, maximum_sampling_rate => 96, maximum_channel_count => 2,
		hires => JSON::PP::true, hires_streamable => JSON::PP::true, streamable => JSON::PP::true, parental_warning => JSON::PP::false,
		released_at => 1600000000 + $i, release_date_original => '2020-09-13', release_date_stream => '2020-09-13',
		upc => "0000000000$i", url => "https://www.qobuz.com/album/$i", product_type => 'album', genres_list => [ 'Electronic', 'Dance' ],
		artist => { id => 1000 + ($i % 7), name => "Artista $i", slug => "artista-$i", albums_count => 20, picture => undef },
		artists => [ { id => 1000 + ($i % 7), name => "Artista $i", roles => [ 'main-artist' ] } ],
		label => { id => 50 + $i, name => "Etichetta $i", slug => "etichetta-$i", albums_count => 300 },
		genre => { id => 64, name => 'Electronic', slug => 'electronic', path => [ 64 ], color => '#0070ef' },
		image => { small => "https://static.qobuz.com/images/covers/$i\_230.jpg", thumbnail => "https://static.qobuz.com/images/covers/$i\_50.jpg",
		           large => "https://static.qobuz.com/images/covers/$i\_600.jpg", back => undef },
		ai_generated => ($i % 41 == 40 ? JSON::PP::true : JSON::PP::false) };
}

sub risultati_finti {
	my ($type, $limit, $offset) = @_;
	my @i = grep { $_ < $DISPONIBILI } $offset .. $offset + $limit - 1;
	my @items = map {
		my $i = $_;
		$type eq 'artists'   ? { id => 2000 + $i, name => "Artista cercato $i", slug => "artista-$i", albums_count => 40,
		                         picture => ($i % 2 ? undef : "https://static.qobuz.com/images/artists/$i.jpg"),
		                         image => ($i % 2 ? undef : { small => "s$i", medium => "m$i", large => "l$i", extralarge => "x$i", mega => "g$i" }) } :
		$type eq 'albums'    ? album_finto($i) :
		$type eq 'playlists' ? { id => 3000 + $i, name => "Playlist $i", description => "Descrizione della playlist $i " x 4,
		                         tracks_count => ($i % 7 == 3 ? 0 : 40), duration => 9000, is_public => JSON::PP::true,
		                         owner => { id => 9, name => "utente$i" }, users_count => 100 + $i, genres => [ { id => 64, name => 'Electronic' } ],
		                         images => [ map { "https://static.qobuz.com/images/playlists/$i-$_.jpg" } 1 .. 4 ],
		                         images150 => [ map { "https://static.qobuz.com/images/playlists/$i-$_-150.jpg" } 1 .. 4 ],
		                         images300 => [ map { "https://static.qobuz.com/images/playlists/$i-$_-300.jpg" } 1 .. 4 ],
		                         created_at => 1600000000, updated_at => 1700000000 } :
		$type eq 'tracks'    ? { id => 50000 + $i, title => "Brano numero $i", version => ($i % 6 ? undef : 'Radio Edit'), duration => 200 + $i,
		                         track_number => 1 + $i % 12, media_number => 1, isrc => "XX00000$i", copyright => "(P) 2020 Etichetta",
		                         maximum_bit_depth => 24, maximum_sampling_rate => 96, maximum_channel_count => 2,
		                         streamable => JSON::PP::true, hires => JSON::PP::true, hires_streamable => JSON::PP::true, parental_warning => JSON::PP::false,
		                         performer => { id => ($i % 5 < 3 ? 777 : 800 + $i), name => ($i % 5 < 3 ? 'Artista cercato' : "Altro $i") },
		                         composer => { id => 5, name => 'Compositore' }, performers => "Artista cercato, MainArtist - Altro, Producer",
		                         album => album_finto($i) } :
		die "tipo $type non previsto";
	} @i;
	return { query => 'prova', $type => { items => \@items, total => $DISPONIBILI, limit => $limit, offset => $offset } };
}

sub risposta_per {
	my ($url) = @_;
	my ($path, $q) = $url =~ m{qobuz\.com/api\.json/0\.2/([^?]+)\?(.*)} or die "url inatteso $url";
	my %q = map { my ($k, $v) = split /=/, $_, 2; ($k => $v // '') } split /&/, $q;
	push @CHIAMATE, { path => $path, %q };
	my $r = $path eq 'catalog/search' ? risultati_finti($q{type}, $q{limit} || 50, $q{offset} || 0)
	      : $path eq 'artist/get'     ? { id => $q{artist_id}, name => "Artista $q{artist_id}", image => { small => "s", medium => "m", large => "l$q{artist_id}" },
	                                      $q{extra} ? (albums => { items => [ map { album_finto($_) } 0 .. min($q{limit} || 200, 60) - 1 ], total => 60 }) : () }
	      : die "percorso inatteso $path";
	my $testo = JSON::PP->new->canonical->encode($r);
	$DECODIFICATO{$testo} = $r;
	$BYTE_RETE += length $testo;
	return $testo;
}

package Slim::Networking::SimpleAsyncHTTP;
no warnings 'redefine';
sub new { my ($class, $cb, $ecb, $opts) = @_; bless { cb => $cb }, $class }
sub get { my ($self, $url) = @_; my $c = main::risposta_per($url); $self->{cb}->(bless({ c => $c }, 'Finti::Risposta')) }
package Finti::Risposta;
sub content { $_[0]->{c} }
package main;

require Plugins::Qobuz::API::Common;
require Plugins::Qobuz::API;
require Plugins::Qobuz::Plugin;

{
	no warnings 'redefine', 'once';
	*Plugins::Qobuz::API::decode_json = sub { dclone($DECODIFICATO{$_[0]} // die "contenuto sconosciuto") };
	*Plugins::Qobuz::API::Common::getToken = sub { 'gettone' };
	*Plugins::Qobuz::API::userId = sub { 'u1' } unless defined &Plugins::Qobuz::API::userId;
	*Plugins::Qobuz::API::client = sub { undef } unless defined &Plugins::Qobuz::API::client;
	my $api = bless {}, 'Plugins::Qobuz::API';
	*Plugins::Qobuz::Plugin::getAPIHandler = sub { $api };
}

# --- XMLBrowser imitato ----------------------------------------------------------------------------------------
sub cerca {
	my ($type, $params, $extra) = @_;
	my $feed;
	Plugins::Qobuz::Plugin::QobuzSearch(undef, sub { $feed = shift }, { search => 'prova', isControl => 1, %$params },
		{ q => 'prova', type => $type, %{ $extra || {} } });
	return $feed;
}

# ultimo livello: XMLBrowser chiede index - j, quantity + j, poi taglia [index, index + quantity) tenendo conto di offset
sub pagina {
	my ($type, $index, $quantity, $extra) = @_;
	my $j = $index < 10 ? $index : 10;
	my $feed = cerca($type, { index => $index - $j, quantity => $quantity + $j }, $extra) || { items => [] };
	my $items  = $feed->{items} || [];
	my $offset = $feed->{offset} || 0;
	my $count  = $feed->{total} || ($offset + scalar @$items);
	my @voci;
	for my $k ($index .. min($index + $quantity, $count) - 1) {
		my $v = $items->[$k - $offset];
		push @voci, $v if $v;
	}
	return (\@voci, $count);
}

sub chiave { my $v = shift; ($v->{passthrough} && $v->{passthrough}->[0] && (($v->{passthrough}->[0]->{artistId}) || $v->{passthrough}->[0]->{playlist_id} || $v->{passthrough}->[0]->{album_id})) || $v->{play} || $v->{url} && !ref $v->{url} && $v->{url} || $v->{name} }

# --- scenari: le letture che fa Morph (LyrionExplore.LIMIT: artisti 8, album 12, brani 25, playlist 10) ----------
my @SCENARI = (
	[ 'ricerca: artisti (8)',        sub { pagina('artists', 0, 8) } ],
	[ 'ricerca: album (12)',         sub { pagina('albums', 0, 12) } ],
	[ 'ricerca: brani (25)',         sub { pagina('tracks', 0, 25) } ],
	[ 'ricerca: playlist (10)',      sub { pagina('playlists', 0, 10); pagina('playlists', 0, 10) } ],
	[ 'brani dell\'artista (10)',    sub { pagina('tracks', 0, 10, { artistId => 777 }) } ],
	[ 'brani, seconda pagina (25-49)', sub { pagina('tracks', 25, 25) } ],
);

sub azzera { %Finti::CACHE = (); @CHIAMATE = (); $BYTE_RETE = 0; $BYTE_CACHE = 0; $SET_CACHE = 0; }

print "VERSIONE $nome\n";
for my $s (@SCENARI) {
	my ($titolo, $fai) = @$s;
	my (@tempi, @tempiCaldi, $chiamate, $rete, $bcache, $scache, $foto, $voci);
	for my $g (1 .. $giri) {
		azzera();
		my $t0 = time; my @r = $fai->(); my $t = time - $t0;
		push @tempi, $t * 1000;
		$chiamate = scalar grep { $_->{path} eq 'catalog/search' } @CHIAMATE;
		$foto = scalar grep { $_->{path} eq 'artist/get' } @CHIAMATE;
		my @lim = map { "$_->{limit}\@$_->{offset}" } map { { limit => $_->{limit} // '?', offset => $_->{offset} // 0 } } grep { $_->{path} eq 'catalog/search' } @CHIAMATE;
		$chiamate = scalar(@lim) . " (" . join(' ', @lim) . ")";
		($rete, $bcache, $scache) = ($BYTE_RETE, $BYTE_CACHE, $SET_CACHE);
		$voci = scalar @{ $r[0] || [] };
		# subito dopo, la stessa lettura dalla cache (tornare indietro, ricerca ripetuta)
		my $t1 = time; $fai->(); push @tempiCaldi, (time - $t1) * 1000;
	}
	my @o = sort { $a <=> $b } @tempi; my @c = sort { $a <=> $b } @tempiCaldi;
	printf "SCENARIO %s | voci %d | chiamate Qobuz %s | artist/get %d | rete %.1f KB | cache %d scritture %.1f KB | freddo mediana %.2f ms (min %.2f, max %.2f) | dalla cache mediana %.2f ms\n",
		$titolo, $voci, $chiamate, $foto, $rete / 1024, $scache, $bcache / 1024, $o[@o / 2], $o[0], $o[-1], $c[@c / 2];
}

# --- correttezza: si scorre tutto a pagine come fa XMLBrowser e si confronta con l'elenco intero ---------------
sub scorri {
	my ($type, $passo, $extra) = @_;
	azzera();
	my @tutte; my $count;
	for (my $index = 0; ; $index += $passo) {
		my ($voci, $c) = pagina($type, $index, $passo, $extra);
		$count = $c;
		push @tutte, map { chiave($_) } @$voci;
		last if $index + $passo >= $c || !@$voci || $index > 400;
	}
	return (\@tutte, $count, scalar grep { $_->{path} eq 'catalog/search' } @CHIAMATE);
}
azzera();
for my $caso ([ 'tracks', 25 ], [ 'playlists', 25 ], [ 'albums', 12 ], [ 'tracks', 10, { artistId => 777 } ]) {
	my ($type, $passo, $extra) = @$caso;
	azzera();
	my $intero = cerca($type, {}, $extra);
	my @rif = map { chiave($_) } @{ $intero->{items} || [] };
	my ($viste, $count, $n) = scorri($type, $passo, $extra);
	my %volte; $volte{$_}++ for @$viste;
	my $doppie = grep { $volte{$_} > 1 } keys %volte;
	my %in = map { $_ => 1 } @$viste;
	my $mancanti = grep { !$in{$_} } @rif;
	my $fuori = 0; for my $k (0 .. min($#rif, $#$viste)) { $fuori++ if $viste->[$k] ne $rif[$k] }
	printf "SCORRI %s%s a pagine di %d | elenco intero %d | viste %d | doppie %d | mancanti %d | fuori posto %d | conteggio finale %d | chiamate Qobuz %d\n",
		$type, ($extra ? ' (artista)' : ''), $passo, scalar @rif, scalar @$viste, $doppie, $mancanti, $fuori, $count, $n;
}
