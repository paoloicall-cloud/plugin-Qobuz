#!/usr/bin/perl
# Search paging against a fake Qobuz which honours limit and offset (t/lib/LMSMock.pm).
#   LMS_SERVER=<Lyrion server folder> perl t/search.t
#
# Lists are read like XMLBrowser does (index - j, quantity + j, then sliced with offset and total): scrolling through
# all of them must show every item exactly once and in order, even when results are filtered out, and no page of
# Qobuz results may be fetched twice.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";

use LMSMock;
use Test::More;
use List::Util qw(min);

package main;
use constant { SCANNER => 0, RESIZER => 0, ISWINDOWS => 0, ISMAC => 0, TRANSCODING => 0, PERFMON => 0, DEBUGLOG => 0,
               INFOLOG => 0, STATISTICS => 0, SB1SLIMP3SYNC => 0, WEBUI => 0, NOMYSB => 1, LOCALFILE => 0,
               NOBROWSECACHE => 0, SLIM_SERVICE => 0, NOUPNP => 1, ISACTIVEPERL => 0 };
BEGIN { $main::VERSION = '9.1.1'; require Slim::Utils::Versions; }

require Plugins::Qobuz::API::Common;
require Plugins::Qobuz::API;
require Plugins::Qobuz::Plugin;

my $ME = 111;
$LMSMock::PREFS{accounts} = { $ME => { token => 'TOKEN', userdata => { id => $ME, login => 'tester', display_name => 'Tester' } } };
$LMSMock::PREFS{preferredFormat} = 6;
Plugins::Qobuz::API->init(unpack('H*', '123456789secret'));

my $PAGE  = Plugins::Qobuz::Plugin::SEARCH_PAGE_SIZE();
my $MAX   = Plugins::Qobuz::API::Common::QOBUZ_DEFAULT_LIMIT();
my $ARTIST = 777;

# --- a fake Qobuz with 300 results of each type ---------------------------------------------------------------
# 1 playlist in 7 is empty, 2 tracks in 5 are by another performer, 2 albums in 3 are by another artist, 1 album in 4
# is AI generated: the filters have work to do.

my $AVAILABLE = 300;

sub album {
	my $i = shift;
	my $name = $i % 3 ? "Other $i" : 'The Artist';
	return { id => "al$i", title => "Album $i", streamable => 1, released_at => 1600000000, release_date_stream => '2020-09-13',
	         artist => { id => $i % 3 ? 900 + $i : $ARTIST, name => $name }, artists => [ { name => $name, roles => ['main-artist'] } ],
	         image => { large => "cover$i" }, ai_generated => ($i % 4 == 1 ? 1 : 0) };
}

sub result {
	my ($type, $i) = @_;
	return $type eq 'albums'    ? album($i)
	     : $type eq 'artists'   ? { id => 2000 + $i, name => "Artist $i", picture => ($i % 2 ? undef : "pic$i") }
	     : $type eq 'playlists' ? { id => 3000 + $i, name => "Playlist $i", tracks_count => ($i % 7 == 3 ? 0 : 40), owner => { id => 9, name => 'someone' },
	                                images300 => [ "pl$i" ] }
	     : { id => 50000 + $i, title => "Track $i", duration => 200, streamable => 1, album => album($i),
	         performer => $i % 5 < 3 ? { id => $ARTIST, name => 'The Artist' } : { id => 800 + $i, name => "Other $i" } };
}

LMSMock::qobuz(
	'catalog/search' => sub {
		my $q = shift;
		my ($limit, $offset) = ($q->{limit} || 50, $q->{offset} || 0);
		my @i = grep { $_ < $AVAILABLE } $offset .. $offset + $limit - 1;
		(200, { query => $q->{query}, $q->{type} => { items => [ map { result($q->{type}, $_) } @i ], total => $AVAILABLE, limit => $limit, offset => $offset } });
	},
	'artist/get' => sub { (200, { id => $_[0]->{artist_id}, name => 'x', image => { large => "big$_[0]->{artist_id}" } }) },
);

# what the client should see: the first QOBUZ_DEFAULT_LIMIT results, filtered
sub expected {
	my ($type, $filter) = @_;
	return [ map { key(result($type, $_)) } grep { $filter->(result($type, $_)) } 0 .. $MAX - 1 ];
}

sub key {
	my $v = shift;
	return $v->{id} if !$v->{passthrough} && !$v->{url};           # a Qobuz result
	my $p = ($v->{passthrough} || [])->[0] || {};
	return $p->{album_id} // $p->{artistId} // $p->{playlist_id} // ($v->{play} || $v->{url}) =~ s/^qobuz:\/\/(\d+)\..*/$1/r;
}

# --- XMLBrowser imitated -----------------------------------------------------------------------------------------

sub search {
	my ($type, $params, $extra) = @_;
	my $feed;
	Plugins::Qobuz::Plugin::QobuzSearch(undef, sub { $feed = shift }, { search => ($extra && $extra->{q}) || 'test', %$params },
		{ q => 'test', type => $type, %{ $extra || {} } });
	return $feed;
}

# the last menu level: XMLBrowser asks for index - j, quantity + j, then takes [index, index + quantity)
sub page {
	my ($type, $index, $quantity, $extra) = @_;
	my $j = min($index, 10);
	my $feed   = search($type, { index => $index - $j, quantity => $quantity + $j }, $extra) || { items => [] };
	my $offset = $feed->{offset} || 0;
	my $count  = $feed->{total} // ($offset + scalar @{ $feed->{items} });
	my @items  = grep { defined } map { $feed->{items}->[$_ - $offset] } $index .. min($index + $quantity, $count) - 1;
	return (\@items, $count);
}

sub searches { map { "$_->{params}->{limit}\@" . ($_->{params}->{offset} || 0) } LMSMock::requests('catalog/search') }

sub fresh { @LMSMock::REQUESTS = (); %LMSMock::CACHE = (); }

# --- scrolling through everything --------------------------------------------------------------------------------

my @CASES = (
	[ 'albums',             12, undef,                                sub { 1 } ],
	[ 'artists',             8, undef,                                sub { 1 } ],
	[ 'tracks',             25, undef,                                sub { 1 } ],
	[ 'playlists',          10, undef,                                sub { $_[0]->{tracks_count} } ],
	[ 'playlists',          25, undef,                                sub { $_[0]->{tracks_count} } ],
	[ "artist's songs",     10, { artistId => $ARTIST },              sub { $_[0]->{performer}->{id} == $ARTIST } ],
	[ "artist's releases",  10, { artistId => $ARTIST, q => 'the artist' }, sub { $_[0]->{artist}->{id} == $ARTIST } ],
	[ 'albums (hideAI)',     7, { hideAI => 1 },                      sub { !$_[0]->{ai_generated} } ],
);

for my $case (@CASES) {
	my ($name, $step, $extra, $filter) = @$case;
	my $type = $name =~ /songs/ ? 'tracks' : $name =~ /releases/ ? 'albums' : $name =~ s/ .*//r;
	$extra = { %{ $extra || {} } };
	local $LMSMock::PREFS{hideAI} = delete $extra->{hideAI};

	my $want = expected($type, $filter);

	fresh();
	my (@seen, $count);
	for (my $index = 0; $index < 1000; $index += $step) {
		my ($items, $c) = page($type, $index, $step, $extra);
		push @seen, map { key($_) } @$items;
		$count = $c;
		last if $index + $step >= $c;
	}

	my %times; $times{$_}++ for @seen;
	is_deeply(\@seen, $want, "$name, $step at a time: every item once, in order (" . scalar(@$want) . ')');
	is(scalar(grep { $times{$_} > 1 } keys %times), 0, "$name: no duplicates");
	is($count, scalar @$want, "$name: the final total is exact");

	my @pages = searches();
	my %fetched; $fetched{$_}++ for @pages;
	is(scalar(grep { $fetched{$_} > 1 } keys %fetched), 0, "$name: no page fetched twice (@pages)");
	ok(!grep({ !/^$PAGE\@\d+$/ } @pages), "$name: always $PAGE results per page");
	is(scalar @pages, $MAX / $PAGE, "$name: " . ($MAX / $PAGE) . " pages for the whole list");

	# play all/add all: no slice asked, the same list
	@LMSMock::REQUESTS = ();
	my $all = search($type, {}, $extra);
	is_deeply([ map { key($_) } @{ $all->{items} } ], $want, "$name: the whole list in one go");
	is(scalar(() = searches()), 0, "$name: the whole list comes from the cache");
}

# --- what a typical client does: the first page of each type -----------------------------------------------------

for my $first ([ 'artists', 8 ], [ 'albums', 12 ], [ 'tracks', 25 ], [ 'playlists', 10 ], [ 'tracks', 10, { artistId => $ARTIST } ]) {
	my ($type, $n, $extra) = @$first;
	fresh();
	my ($items) = page($type, 0, $n, $extra);
	is(scalar @$items, $n, "first page of $type" . ($extra ? ' (artist)' : '') . ": $n items");
	is_deeply([ searches() ], [ "$PAGE\@0" ], "first page of $type" . ($extra ? ' (artist)' : '') . ': one request');
	is(scalar(() = LMSMock::requests('artist/get')), $type eq 'artists' ? $n / 2 : 0, "first page of $type: pictures looked up only for the items shown");

	@LMSMock::REQUESTS = ();
	page($type, 0, $n, $extra);
	is(scalar(() = searches()), 0, "first page of $type again: from the cache");
}

fresh();
my ($second) = page('tracks', 25, 25);
is_deeply([ map { key($_) } @$second ], [ map { 50000 + $_ } 25 .. 49 ], 'second page of tracks: items 25 to 49');
is_deeply([ searches() ], [ "$PAGE\@0" ], 'second page of tracks: still the first page of results');

fresh();
my ($third) = page('tracks', 50, 25);
is_deeply([ map { key($_) } @$third ], [ map { 50000 + $_ } 50 .. 74 ], 'third page of tracks: items 50 to 74');
is_deeply([ searches() ], [ "$PAGE\@0", "$PAGE\@50" ], 'third page of tracks: one page after the other');

# --- the rest ----------------------------------------------------------------------------------------------------

fresh();
my $feed = search('', {});
is_deeply([ map { $_->{passthrough}->[0]->{type} } @{ $feed->{items} } ], [ qw(albums artists tracks playlists) ], 'no type: one folder per type');
is(scalar @LMSMock::REQUESTS, 0, 'no type: no request');

fresh();
Plugins::Qobuz::Plugin::getAPIHandler($ME)->search(sub {}, 'test', 'albums', { limit => 1000 });
is_deeply([ searches() ], [ '500@0' ], 'the limit is capped to what Qobuz allows');

# an artist of the local library, without a Qobuz ID: looked up by name, on the first page of results only
{
	no warnings qw(redefine once);
	local *Slim::Schema::resultset = sub { bless {}, 'TestContributors' };
	local *TestContributors::find = sub { bless {}, 'TestContributor' };
	local *TestContributor::extIds = sub { [] };
	local *TestContributor::name = sub { 'Artist 3' };
	local *TestContributor::namesearch = sub { 'ARTIST 3' };
	local *Slim::Utils::Text::ignoreCase = sub { uc $_[0] };
	my $found;
	local *Plugins::Qobuz::Plugin::QobuzArtist = sub { $found = $_[3]->{artistId} };

	fresh();
	Plugins::Qobuz::Plugin::browseArtistMenu(undef, sub {}, { index => 0, quantity => 100 }, { artist_id => 42 });
	is_deeply([ searches() ], [ "$PAGE\@0" ], 'artist by name: one page of results');
	is($found, 2003, 'artist by name: found');
}

my $qobuz = $LMSMock::HANDLERS{'catalog/search'};

fresh();
LMSMock::qobuz('catalog/search' => sub { (500, 'down') });
is(search('albums', { index => 0, quantity => 10 }), undef, 'Qobuz down: no result');
LMSMock::qobuz('catalog/search' => $qobuz);
is(scalar @{ search('albums', { index => 0, quantity => 10 })->{items} }, 10, 'Qobuz back: the failure was not cached');

fresh();
LMSMock::qobuz('catalog/search' => sub { $_[0]->{offset} ? (500, 'down') : $qobuz->(@_) });
my ($short, $total) = page('tracks', 50, 25);
is(scalar @$short, 0, 'second page of results fails: nothing beyond the first one');
is($total, $PAGE, 'second page of results fails: the total says so');
LMSMock::qobuz('catalog/search' => $qobuz);
($short) = page('tracks', 50, 25);
is_deeply([ map { key($_) } @$short ], [ map { 50000 + $_ } 50 .. 74 ], 'Qobuz back: the second page of results is there');

done_testing();
