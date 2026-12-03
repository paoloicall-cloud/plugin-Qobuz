#!/usr/bin/perl
# Playlist and favorites management: API calls, CLI commands and menus, against a fake Qobuz (t/lib/LMSMock.pm).
#   LMS_SERVER=<Lyrion server folder> perl t/manage.t

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib";

use LMSMock;
use Test::More;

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

# --- a fake Qobuz with playlists ----------------------------------------------------------------------------

my (%playlists, $nextPlaylistId, $nextEntryId, %favorites);

sub track { my $id = shift; return { id => $id, title => "Track $id", duration => 100, streamable => 1, album => { id => "al$id", title => 'Album', image => { large => 'img' } }, performer => { id => 1, name => 'Artist' } } }

sub summary {
	my $p = shift;
	return { map({ ($_ => $p->{$_}) } qw(id name description is_public is_collaborative owner)), tracks_count => scalar @{ $p->{entries} }, duration => 100 * @{ $p->{entries} } };
}

sub withTracks {
	my $p = shift;
	my $s = summary($p);
	$s->{tracks} = { total => scalar @{ $p->{entries} }, limit => 500, offset => 0,
	                 items => [ map { { %{ track($_->{track}) }, playlist_track_id => $_->{entry} } } @{ $p->{entries} } ] };
	return $s;
}

sub err { my ($code, $msg) = @_; return ($code, { status => 'error', code => $code, message => $msg }) }

sub bool { my $v = shift; return defined $v ? ($v eq 'true' ? 1 : 0) : undef }

sub fakeQobuz {
	%playlists = (
		500 => { id => 500, name => 'Mine', description => '', is_public => 0, is_collaborative => 0, owner => { id => $ME, name => 'tester' },
		         entries => [ map { { track => $_, entry => 9000 + $_ } } 1..4 ] },
		600 => { id => 600, name => 'Not mine', description => '', is_public => 1, is_collaborative => 0, owner => { id => 222, name => 'other' },
		         entries => [ { track => 7, entry => 9107 } ], followed => 1 },
		700 => { id => 700, name => 'Shared', description => '', is_public => 1, is_collaborative => 1, owner => { id => 333, name => 'friend' },
		         entries => [], followed => 1 },
		800 => { id => 800, name => 'Someone else', description => '', is_public => 1, is_collaborative => 0, owner => { id => 444, name => 'x' },
		         entries => [ { track => 8, entry => 9108 } ] },
	);
	$nextPlaylistId = 1000;
	$nextEntryId = 20000;
	%favorites = (albums => ['al1'], tracks => [1], artists => [5]);

	LMSMock::qobuz(
		'user/get' => sub { (200, { id => $ME }) },
		'playlist/getUserPlaylists' => sub {
			(200, { playlists => { items => [ map { summary($playlists{$_}) } grep { $playlists{$_}->{owner}->{id} == $ME || $playlists{$_}->{followed} } sort keys %playlists ] } });
		},
		'playlist/get' => sub {
			my $p = $playlists{ $_[0]->{playlist_id} } or return err(404, 'Playlist not found');
			(200, withTracks($p));
		},
		'playlist/create' => sub {
			my $q = shift;
			return err(400, 'name missing') unless $q->{name};
			my $id = $nextPlaylistId++;
			$playlists{$id} = { id => $id, name => $q->{name}, description => $q->{description} // '', is_public => bool($q->{is_public}) // 1,
			                    is_collaborative => bool($q->{is_collaborative}) // 0, owner => { id => $ME, name => 'tester' }, entries => [] };
			(200, summary($playlists{$id}));
		},
		'playlist/update' => sub {
			my $q = shift;
			my $p = $playlists{ $q->{playlist_id} } or return err(404, 'Playlist not found');
			return err(403, 'Not allowed') unless $p->{owner}->{id} == $ME;
			$p->{name} = $q->{name} if defined $q->{name};
			$p->{description} = $q->{description} if defined $q->{description};
			$p->{$_} = bool($q->{$_}) foreach grep { defined $q->{$_} } qw(is_public is_collaborative);
			(200, summary($p));
		},
		'playlist/delete' => sub {
			my $q = shift;
			my $p = $playlists{ $q->{playlist_id} } or return err(404, 'Playlist not found');
			delete $playlists{ $q->{playlist_id} };
			(200, { status => 'success' });
		},
		'playlist/addTracks' => sub {
			my $q = shift;
			my $p = $playlists{ $q->{playlist_id} } or return err(404, 'Playlist not found');
			my @ids = split /,/, $q->{track_ids};
			# as the real Qobuz: with no_duplicate=true, one track already there -> nothing added, "409 Conflict",
			# no JSON (measured on 2026-12-02)
			if ($q->{no_duplicate} eq 'true') {
				my %there = map { $_->{track} => 1 } @{ $p->{entries} };
				return (409, 'Conflict') if grep { $there{$_} } @ids;
			}
			push @{ $p->{entries} }, { track => $_, entry => $nextEntryId++ } for @ids;
			(200, summary($p));
		},
		'playlist/deleteTracks' => sub {
			my $q = shift;
			my $p = $playlists{ $q->{playlist_id} } or return err(404, 'Playlist not found');
			my %del = map { $_ => 1 } split /,/, $q->{playlist_track_ids};
			$p->{entries} = [ grep { !$del{$_->{entry}} } @{ $p->{entries} } ];
			(200, summary($p));
		},
		# insert_before: position counted from 1 in the playlist as it is before the move (count + 1 = the end),
		# as measured with the real Qobuz
		'playlist/updateTracksPosition' => sub {
			my $q = shift;
			my $p = $playlists{ $q->{playlist_id} } or return err(404, 'Playlist not found');
			my %move = map { $_ => 1 } split /,/, $q->{playlist_track_ids};
			my @entries = @{ $p->{entries} };
			my @moved = grep { $move{$_->{entry}} } @entries;
			my $before = $q->{insert_before} >= 1 ? $entries[ $q->{insert_before} - 1 ] : $entries[0];
			my @rest = grep { !$move{$_->{entry}} } @entries;
			my ($at) = $before ? grep { $rest[$_] == $before } 0..$#rest : ();
			$at //= scalar @rest;
			splice @rest, $at, 0, @moved;
			$p->{entries} = \@rest;
			(200, summary($p));
		},
		'playlist/subscribe'   => sub { my $p = $playlists{ $_[0]->{playlist_id} } or return err(404, 'Playlist not found'); $p->{followed} = 1; (200, { status => 'success' }) },
		'playlist/unsubscribe' => sub { my $p = $playlists{ $_[0]->{playlist_id} } or return err(404, 'Playlist not found'); $p->{followed} = 0; (200, { status => 'success' }) },
		'favorite/getUserFavoriteIds' => sub { (200, { %favorites }) },
		'favorite/create' => sub {
			my $q = shift;
			foreach my $type (qw(album track artist)) {
				push @{ $favorites{"${type}s"} }, split /,/, $q->{"${type}_ids"} if $q->{"${type}_ids"};
			}
			(200, { status => 'success' });
		},
		'favorite/delete' => sub {
			my $q = shift;
			foreach my $type (qw(album track artist)) {
				my %del = map { $_ => 1 } split /,/, ($q->{"${type}_ids"} || '');
				$favorites{"${type}s"} = [ grep { !$del{$_} } @{ $favorites{"${type}s"} } ];
			}
			(200, { status => 'success' });
		},
		'album/get' => sub {
			my $id = $_[0]->{album_id};
			return err(404, 'Album not found') unless $id eq 'ALB';
			(200, { id => 'ALB', title => 'An album', streamable => 1, tracks => { total => 3, limit => 500, items => [ map { track($_) } 31..33 ] } });
		},
	);
}

sub order { my $id = shift; return join ',', map { $_->{track} } @{ $playlists{$id}->{entries} } }

sub cli {
	my ($path, $params, $client) = @_;
	my $request = LMSMock::Request->new($path, $params, $client);
	my %dispatch = (playlists => \&Plugins::Qobuz::Manage::cliPlaylists, userplaylist => \&Plugins::Qobuz::Manage::cliPlaylist, favorite => \&Plugins::Qobuz::Manage::cliFavorite,
		trackdetails => \&Plugins::Qobuz::Manage::cliTrackDetails);
	$request->{params}->{_action} = $path->[2] if @$path > 2;
	$dispatch{ $path->[1] }->($request);
	return $request;
}

my $api = Plugins::Qobuz::Plugin::getAPIHandler($ME);
ok($api, 'API handler for the test account');

# --- insertBefore ---------------------------------------------------------------------------------------------

{
	my $ib = \&Plugins::Qobuz::Manage::insertBefore;
	is($ib->(4, 3, 0), 1, 'last to top: before the 1st');
	is($ib->(4, 0, 3), 5, 'first to bottom: before the 5th (end)');
	is($ib->(4, 1, 2), 4, 'one down: before the 4th');
	is($ib->(4, 2, 1), 2, 'one up: before the 2nd');
	is($ib->(4, 2, 2), undef, 'same place: nothing to do');
	is($ib->(4, 1, 99), 5, 'target beyond the end: to the end');
	is($ib->(4, 9, 0), undef, 'source outside the playlist: nothing');
}

# --- API calls ------------------------------------------------------------------------------------------------

LMSMock::reset(); fakeQobuz();
{
	my $result;
	$api->createPlaylist(sub { $result = shift }, { name => 'New one', description => 'd', is_public => 0 });
	my ($req) = LMSMock::requests('playlist/create');
	is($req->{params}->{name}, 'New one', 'create: name sent');
	is($req->{params}->{is_public}, 'false', 'create: is_public=false sent');
	is($req->{params}->{user_auth_token}, 'TOKEN', 'create: user token sent');
	ok(!exists $req->{params}->{is_collaborative}, 'create: is_collaborative not sent when not given');
	is($result->{id}, 1000, 'create: playlist returned');

	# a cached list of playlists is forgotten after a change
	$LMSMock::CACHE{probe} = 1;
	my @keys = grep { /getUserPlaylists/ } keys %LMSMock::CACHE;
	is(scalar @keys, 0, 'create: no cached list of playlists left');

	$api->getUserPlaylists(sub {});
	ok((grep { /getUserPlaylists/ } keys %LMSMock::CACHE), 'list of playlists cached after reading it');
	$api->updatePlaylist(sub { $result = shift }, { playlist_id => 1000, name => 'Renamed', is_public => 1 });
	ok(!(grep { /getUserPlaylists/ } keys %LMSMock::CACHE), 'update: cached list of playlists forgotten');
	is($playlists{1000}->{name}, 'Renamed', 'update: renamed');
	is($playlists{1000}->{is_public}, 1, 'update: made public');
	($req) = LMSMock::requests('playlist/update');
	ok(!exists $req->{params}->{description}, 'update: description not sent when not given');

	# tracks of a playlist are cached by getPlaylistTracks, and forgotten after a change
	$api->getPlaylistTracks(sub {}, 500);
	ok((grep { /playlist%2Fget|playlist\/get/ && /playlist_id=500/ } keys %LMSMock::CACHE), 'tracks of playlist 500 cached');
	$api->addPlaylistTracks(sub { $result = shift }, 500, [ 1, 5 ]);
	ok(!(grep { /playlist\/get\?/ && /playlist_id=500/ } keys %LMSMock::CACHE), 'add: cached tracks of playlist 500 forgotten');
	is(order(500), '1,2,3,4,5', 'add: duplicate skipped (no_duplicate=true), new track at the end');

	@LMSMock::REQUESTS = ();
	$api->addPlaylistTracks(sub { $result = shift }, 1000, [ 101..220 ]);
	my @adds = LMSMock::requests('playlist/addTracks');
	is(scalar @adds, 3, 'add 120 tracks: 3 requests');
	is(join(' ', map { scalar split /,/, $_->{params}->{track_ids} } @adds), '50 50 20', 'add 120 tracks: batches of 50');
	is($result->{tracks_count}, 120, 'add 120 tracks: result of the last batch');

	$api->deletePlaylistTracks(sub { $result = shift }, 500, [ 9002, 9003 ]);
	is(order(500), '1,4,5', 'deleteTracks: entries removed');

	$api->movePlaylistTracks(sub { $result = shift }, 500, [ 9001 ], 4);
	is(order(500), '4,5,1', 'updateTracksPosition: moved to the end');

	$api->deletePlaylist(sub { $result = shift }, 1000);
	ok(!$playlists{1000}, 'delete: playlist gone');

	$api->subscribePlaylist(sub { $result = shift }, 800);
	ok($playlists{800}->{followed}, 'subscribe: followed');
	$api->unsubscribePlaylist(sub { $result = shift }, 800);
	ok(!$playlists{800}->{followed}, 'unsubscribe: not followed');

	# errors: the message of Qobuz is passed on
	$api->updatePlaylist(sub { $result = shift }, { playlist_id => 600, name => 'x' });
	is($result->{status}, 'error', 'error: status');
	is($result->{message}, 'Not allowed', 'error: message of Qobuz');
	is($result->{code}, 403, 'error: code of Qobuz');

	$api->getPlaylist(sub { $result = shift }, 4242);
	is($result->{message}, 'Playlist not found', 'getPlaylist: error of Qobuz passed on');

	$api->addPlaylistTracks(sub { $result = shift }, 500, []);
	is($result->{status}, 'error', 'add without tracks: error, no request');

	$api->createFavorite(sub { $result = shift }, { album_ids => 'al9' });
	is($result->{status}, 'success', 'favorite/create still works');
}

# --- CLI ------------------------------------------------------------------------------------------------------

LMSMock::reset(); fakeQobuz();
{
	my $r = cli(['qobuz', 'playlists'], {});
	is($r->status, 'done', 'playlists: done');
	is($r->results->{status}, 'ok', 'playlists: ok');
	is($r->results->{count}, 3, 'playlists: own and followed (3)');
	my %byId = map { $_->{playlist_id} => $_ } @{ $r->results->{playlists_loop} };
	is($byId{500}->{owned}, 1, 'playlists: 500 owned');
	is($byId{600}->{editable}, 0, 'playlists: 600 not editable');
	is($byId{700}->{editable}, 1, 'playlists: 700 collaborative, editable');

	$r = cli(['qobuz', 'playlists'], { owned => 1 });
	is($r->results->{count}, 2, 'playlists owned:1: only editable ones');

	$r = cli(['qobuz', 'userplaylist', 'tracks'], { playlist_id => 500 });
	is($r->results->{count}, 4, 'tracks: 4');
	is($r->results->{tracks_loop}->[2]->{playlist_track_id}, 9003, 'tracks: playlist_track_id');
	is($r->results->{tracks_loop}->[2]->{url}, 'qobuz://3.flac', 'tracks: url');

	$r = cli(['qobuz', 'userplaylist', 'create'], { name => 'Morph prova CLI', track_ids => '11,12', url => 'qobuz://13.flac,file:///x.flac' });
	is($r->results->{status}, 'ok', 'create: ok');
	my $id = $r->results->{playlist_id};
	is(order($id), '11,12,13', 'create: with tracks from track_ids and url');
	is($r->results->{skipped}, 1, 'create: non-Qobuz URL skipped');
	is($playlists{$id}->{is_public}, 0, 'create: private by default');

	$r = cli(['qobuz', 'userplaylist', 'create'], { name => ' ' });
	is($r->results->{status}, 'error', 'create without name: error');

	$r = cli(['qobuz', 'userplaylist', 'create'], { name => 'x', album_id => 'NOPE' });
	is($r->results->{error}, 'album NOPE not found', 'create with unknown album: error, before creating');
	is(scalar(grep { $_->{name} eq 'x' } values %playlists), 0, 'create with unknown album: no empty playlist left');

	my $client = LMSMock::Client->new('qobuz://21.flac', 'file:///local.flac', 'qobuz://22.flac');
	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => $id, queue => 1, album_id => 'ALB' }, $client);
	is($r->results->{status}, 'ok', 'add queue + album: ok');
	is(order($id), '11,12,13,21,22,31,32,33', 'add queue + album: queue first, then the album');
	is($r->results->{added}, 5, 'add: added count');
	is($r->results->{skipped}, 1, 'add: local file of the queue skipped');

	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => $id, track_ids => '11,12' });
	is($r->results->{status}, 'ok', 'add only tracks already there: ok (Qobuz says 409)');
	is($r->results->{added}, 0, 'add only tracks already there: added 0');
	is($r->results->{tracks_count}, 8, 'add only tracks already there: count from the playlist');
	ok(!(grep { $_->{params}->{playlist_id} == $id && $_->{params}->{track_ids} eq '11,12' } LMSMock::requests('playlist/addTracks')),
		'add only tracks already there: nothing sent to Qobuz');

	# a mix of tracks already there and new ones (eg. a whole album with some of its tracks there): the new ones
	# are added - Qobuz would refuse the whole request
	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => $id, track_ids => '12,41,41,13,42' });
	is($r->results->{status}, 'ok', 'add old and new tracks: ok');
	is($r->results->{added}, 2, 'add old and new tracks: the 2 new ones added');
	is(order($id), '11,12,13,21,22,31,32,33,41,42', 'add old and new tracks: new ones at the end, once');

	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => $id, album_id => 'ALB' });
	is($r->results->{added}, 0, 'add an album already there: added 0');

	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => $id, track_ids => '41', duplicates => 1 });
	is($r->results->{added}, 1, 'add with duplicates:1: added again');
	is(order($id), '11,12,13,21,22,31,32,33,41,42,41', 'add with duplicates:1: at the end');
	$r = cli(['qobuz', 'userplaylist', 'remove'], { playlist_id => $id, index => '8,9,10' });
	is(order($id), '11,12,13,21,22,31,32,33', 'remove the tracks of this test again');

	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => $id, queue => 1 });
	is($r->results->{error}, 'queue:1 needs a player', 'add queue without player: error');

	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => 600, track_ids => '1' });
	is($r->results->{error}, 'this playlist can not be changed by this user', 'add to a playlist of someone else: refused');
	ok(!(grep { $_->{params}->{playlist_id} == 600 } LMSMock::requests('playlist/addTracks')), 'add to a playlist of someone else: no request to Qobuz');

	$r = cli(['qobuz', 'userplaylist', 'add'], { playlist_id => 700, track_ids => '1' });
	is($r->results->{status}, 'ok', 'add to a collaborative playlist: ok');

	$r = cli(['qobuz', 'userplaylist', 'update'], { playlist_id => 700, name => 'y' });
	is($r->results->{error}, 'not the owner of this playlist', 'rename a collaborative playlist of someone else: refused');

	$r = cli(['qobuz', 'userplaylist', 'update'], { playlist_id => $id, name => 'Morph prova CLI 2', description => 'desc', public => 1 });
	is($r->results->{status}, 'ok', 'update: ok');
	is($r->results->{name}, 'Morph prova CLI 2', 'update: new name in the answer');
	is($r->results->{is_public}, 1, 'update: public in the answer');
	is($playlists{$id}->{description}, 'desc', 'update: description');

	$r = cli(['qobuz', 'userplaylist', 'update'], { playlist_id => $id });
	is($r->results->{error}, 'nothing to change', 'update without changes: error');

	$r = cli(['qobuz', 'userplaylist', 'remove'], { playlist_id => $id, index => '0,2' });
	is(order($id), '12,21,22,31,32,33', 'remove index:0,2');
	is($r->results->{removed}, 2, 'remove: removed count');

	$r = cli(['qobuz', 'userplaylist', 'remove'], { playlist_id => $id, track_ids => '31' });
	is(order($id), '12,21,22,32,33', 'remove track_ids:31');

	$r = cli(['qobuz', 'userplaylist', 'remove'], { playlist_id => $id, index => '99' });
	is($r->results->{error}, 'index 99 is not in the playlist', 'remove a position that is not there: error');

	$r = cli(['qobuz', 'userplaylist', 'move'], { playlist_id => $id, index => 4, toindex => 0 });
	is(order($id), '33,12,21,22,32', 'move last to top');
	$r = cli(['qobuz', 'userplaylist', 'move'], { playlist_id => $id, index => 0, toindex => 4 });
	is(order($id), '12,21,22,32,33', 'move first to bottom');
	$r = cli(['qobuz', 'userplaylist', 'move'], { playlist_id => $id, index => 1, toindex => 2 });
	is(order($id), '12,22,21,32,33', 'move one down');
	$r = cli(['qobuz', 'userplaylist', 'move'], { playlist_id => $id, index => 3, toindex => 1 });
	is(order($id), '12,32,22,21,33', 'move two up');
	$r = cli(['qobuz', 'userplaylist', 'move'], { playlist_id => $id, index => 2, toindex => 2 });
	is($r->results->{moved}, 0, 'move to the same place: nothing done');

	$r = cli(['qobuz', 'userplaylist', 'subscribe'], { playlist_id => 800 });
	is($r->results->{status}, 'ok', 'subscribe: ok');
	ok($playlists{800}->{followed}, 'subscribe: followed');
	$r = cli(['qobuz', 'userplaylist', 'unsubscribe'], { playlist_id => 800 });
	ok(!$playlists{800}->{followed}, 'unsubscribe: not followed');

	$r = cli(['qobuz', 'userplaylist', 'delete'], { playlist_id => 600 });
	is($r->results->{error}, 'not the owner of this playlist', 'delete a playlist of someone else: refused');
	ok($playlists{600}, 'delete a playlist of someone else: still there');

	$r = cli(['qobuz', 'userplaylist', 'delete'], { playlist_id => $id });
	is($r->results->{status}, 'ok', 'delete: ok');
	ok(!$playlists{$id}, 'delete: gone');

	$r = cli(['qobuz', 'userplaylist', 'delete'], { playlist_id => 'abc' });
	is($r->results->{error}, 'playlist_id missing or not a number', 'bad playlist_id: error');

	$r = cli(['qobuz', 'userplaylist', 'nonsense'], { playlist_id => 1 });
	is($r->status, 'baddispatch', 'unknown action: bad dispatch');

	$r = cli(['qobuz', 'userplaylist', 'tracks'], { playlist_id => 1, user_id => 999 });
	is($r->results->{error}, 'unknown user_id 999', 'unknown user_id: error');

	# favorites
	$r = cli(['qobuz', 'favorite', 'ids'], {});
	is($r->results->{album_ids}, 'al1', 'favorite ids: albums');
	is($r->results->{playlist_ids}, '600,700', 'favorite ids: followed playlists');

	$r = cli(['qobuz', 'favorite', 'add'], { album_ids => 'al2', track_ids => '2,3', playlist_ids => '800' });
	is($r->results->{status}, 'ok', 'favorite add: ok');
	is(join(',', @{ $favorites{albums} }), 'al1,al2', 'favorite add: album');
	is(join(',', @{ $favorites{tracks} }), '1,2,3', 'favorite add: tracks');
	ok($playlists{800}->{followed}, 'favorite add: playlist followed');

	$r = cli(['qobuz', 'favorite', 'status'], { type => 'track', id => 3 });
	is($r->results->{favorite}, 1, 'favorite status: track 3 is a favorite');
	$r = cli(['qobuz', 'favorite', 'status'], { type => 'playlist', id => 800 });
	is($r->results->{favorite}, 1, 'favorite status: playlist 800 followed');

	$r = cli(['qobuz', 'favorite', 'remove'], { album_ids => 'al2', track_ids => '2,3', playlist_ids => '800' });
	is(join(',', @{ $favorites{albums} }), 'al1', 'favorite remove: album');
	is(join(',', @{ $favorites{tracks} }), '1', 'favorite remove: tracks');
	ok(!$playlists{800}->{followed}, 'favorite remove: playlist unfollowed');

	$r = cli(['qobuz', 'favorite', 'status'], { type => 'track', id => 3 });
	is($r->results->{favorite}, 0, 'favorite status: track 3 no longer a favorite');

	$r = cli(['qobuz', 'favorite', 'remove'], { playlist_ids => '4242' });
	is($r->results->{status}, 'error', 'favorite remove of an unknown playlist: error');
	is($r->results->{error}, 'Playlist not found', 'favorite remove of an unknown playlist: message of Qobuz');

	$r = cli(['qobuz', 'favorite', 'add'], {});
	is($r->results->{status}, 'error', 'favorite add without ids: error');
}

# --- menus ----------------------------------------------------------------------------------------------------

LMSMock::reset(); fakeQobuz();
{
	my $client = LMSMock::Client->new('qobuz://41.flac');
	$LMSMock::CLIENT_PREFS{userId} = $ME;

	my $menu;
	Plugins::Qobuz::Plugin::QobuzUserPlaylists($client, sub { $menu = shift }, {}, {});
	is($menu->{items}->[0]->{type}, 'search', 'My Playlists: first item creates a playlist (text input)');
	ok($menu->{items}->[1]->{passthrough}->[0]->{queue}, 'My Playlists: second item creates one from the queue');

	# create from the queue through the menu
	my $result;
	$menu->{items}->[1]->{url}->($client, sub { $result = shift }, { search => 'Morph prova menu' }, $menu->{items}->[1]->{passthrough}->[0]);
	my ($new) = grep { $_->{name} eq 'Morph prova menu' } values %playlists;
	ok($new, 'menu create from queue: playlist created');
	is(order($new->{id}), '41', 'menu create from queue: with the queue');
	is($new->{is_public}, 0, 'menu create: private');

	# an empty playlist of the user is listed
	$playlists{1001} = { id => 1001, name => 'Empty', description => '', is_public => 0, is_collaborative => 0, owner => { id => $ME, name => 'tester' }, entries => [] };
	$api->_playlistChanged();
	Plugins::Qobuz::Plugin::QobuzUserPlaylists($client, sub { $menu = shift }, {}, {});
	ok((grep { ($_->{name} // '') eq 'Empty' } @{ $menu->{items} }), 'My Playlists: own empty playlist listed');

	# own playlist: "Manage playlist" at the end
	Plugins::Qobuz::Plugin::QobuzPlaylistGetTracks($client, sub { $menu = shift }, {}, { playlist_id => 500 });
	is(scalar @{ $menu->{items} }, 5, 'own playlist: 4 tracks + manage item');
	is($menu->{items}->[-1]->{name}, 'PLUGIN_QOBUZ_PLAYLIST_MANAGE', 'own playlist: manage item last');

	my $manage;
	$menu->{items}->[-1]->{url}->($client, sub { $manage = shift }, {}, $menu->{items}->[-1]->{passthrough}->[0]);
	my @names = map { $_->{name} =~ s/ .*//r } @{ $manage->{items} };
	is(join(',', @names), 'PLUGIN_QOBUZ_PLAYLIST_RENAME,PLUGIN_QOBUZ_PLAYLIST_DESCRIPTION,PLUGIN_QOBUZ_PLAYLIST_MAKE_PUBLIC,PLUGIN_QOBUZ_PLAYLIST_ADD_QUEUE,PLUGIN_QOBUZ_PLAYLIST_EDIT_TRACKS,PLUGIN_QOBUZ_PLAYLIST_DELETE', 'manage: all actions for the owner');

	# edit tracks: move the 3rd track to the top, then remove it
	my ($edit) = grep { $_->{name} eq 'PLUGIN_QOBUZ_PLAYLIST_EDIT_TRACKS' } @{ $manage->{items} };
	my $third = $edit->{items}->[2];
	my ($top) = grep { $_->{name} eq 'PLUGIN_QOBUZ_PLAYLIST_MOVE_TOP' } @{ $third->{items} };
	$top->{url}->($client, sub { $result = shift }, {}, $top->{passthrough}->[0]);
	is(order(500), '3,1,2,4', 'menu move to top');
	is($result->{items}->[0]->{name}, 'PLUGIN_QOBUZ_PLAYLIST_DONE', 'menu move: done');

	# the same menu item again: the playlist has changed, nothing is done
	$top->{url}->($client, sub { $result = shift }, {}, $top->{passthrough}->[0]);
	is(order(500), '3,1,2,4', 'menu item out of date: nothing changed');
	like($result->{items}->[0]->{name}, qr/the playlist has changed/, 'menu item out of date: message');

	# rename through the text input
	$manage->{items}->[0]->{url}->($client, sub { $result = shift }, { search => 'Mine renamed' }, $manage->{items}->[0]->{passthrough}->[0]);
	is($playlists{500}->{name}, 'Mine renamed', 'menu rename');

	# someone else's playlist: follow / unfollow
	Plugins::Qobuz::Plugin::QobuzPlaylistGetTracks($client, sub { $menu = shift }, {}, { playlist_id => 800 });
	is($menu->{items}->[-1]->{name}, 'PLUGIN_QOBUZ_PLAYLIST_FOLLOW', 'other playlist: follow item');
	$menu->{items}->[-1]->{url}->($client, sub { $result = shift }, {}, $menu->{items}->[-1]->{passthrough}->[0]);
	ok($playlists{800}->{followed}, 'menu follow');
	Plugins::Qobuz::Plugin::QobuzPlaylistGetTracks($client, sub { $menu = shift }, {}, { playlist_id => 800 });
	is($menu->{items}->[-1]->{name}, 'PLUGIN_QOBUZ_PLAYLIST_UNFOLLOW', 'followed playlist: unfollow item');

	# add a track to a playlist: own and collaborative playlists, plus "new playlist"
	my $add = Plugins::Qobuz::Manage::addToPlaylistItem($client, { track_ids => [ 77 ] });
	my $choose;
	$add->{url}->($client, sub { $choose = shift }, {}, $add->{passthrough}->[0]);
	is(join(',', map { $_->{name} } @{ $choose->{items} }), 'PLUGIN_QOBUZ_PLAYLIST_NEW_WITH,Morph prova menu,Empty,Mine renamed,Shared', 'add to playlist: new + editable playlists');
	my ($shared) = grep { $_->{name} eq 'Shared' } @{ $choose->{items} };
	$shared->{url}->($client, sub { $result = shift }, {}, $shared->{passthrough}->[0]);
	is(order(700), '77', 'menu add track to the collaborative playlist');

	# album into a new playlist
	my $addAlbum = Plugins::Qobuz::Manage::addToPlaylistItem($client, { album_id => 'ALB' });
	$addAlbum->{url}->($client, sub { $choose = shift }, {}, $addAlbum->{passthrough}->[0]);
	$choose->{items}->[0]->{url}->($client, sub { $result = shift }, { search => 'Morph prova album' }, $choose->{items}->[0]->{passthrough}->[0]);
	my ($albumList) = grep { $_->{name} eq 'Morph prova album' } values %playlists;
	is(order($albumList->{id}), '31,32,33', 'menu new playlist with an album');

	# delete through the confirmation
	my ($delete) = grep { $_->{name} eq 'PLUGIN_QOBUZ_PLAYLIST_DELETE' } @{ $manage->{items} };
	$delete->{items}->[0]->{url}->($client, sub { $result = shift }, {}, $delete->{items}->[0]->{passthrough}->[0]);
	ok(!$playlists{500}, 'menu delete after confirmation');

	# errors are shown
	Plugins::Qobuz::Manage::_menuUpdate($client, sub { $result = shift }, { search => 'x' }, { playlist_id => 600, field => 'name' });
	like($result->{items}->[0]->{name}, qr/PLUGIN_QOBUZ_PLAYLIST_ERROR Not allowed/, 'menu: error of Qobuz shown');
}

# --- trackdetails: duration and quality from the cache -------------------------------------------------------

LMSMock::reset();
{
	my $format = $LMSMock::PREFS{preferredFormat};
	my $common = 'Plugins::Qobuz::API::Common';

	# precacheTrack keeps the best quality of the track
	my $meta = $common->precacheTrack({ id => 9140024, title => 'T', duration => 274.5, maximum_bit_depth => 24,
		maximum_sampling_rate => 96, album => { id => 'A', title => 'Album' } });
	is($meta->{maxBitDepth}, 24, 'precacheTrack: maxBitDepth');
	is($meta->{maxSampleRate}, 96, 'precacheTrack: maxSampleRate (kHz, as Qobuz sends it)');
	$common->precacheTrack({ id => 9140025, title => 'U', duration => 322, maximum_bit_depth => 16,
		maximum_sampling_rate => 44.1, album => { id => 'A', title => 'Album' } });
	$common->precacheTrack({ id => 9140026, title => 'V', duration => 200, maximum_bit_depth => 24,
		maximum_sampling_rate => 192, album => { id => 'A', title => 'Album' } });

	my $details = sub {
		my ($urls, $client) = @_;
		my $r = cli(['qobuz', 'trackdetails'], { urls => $urls }, $client);
		return $r->results;
	};
	my $json = sub { JSON::PP->new->canonical->encode(shift) };

	# the example of the contract with Morph PC (hi-res FLAC up to 24/192)
	$LMSMock::PREFS{preferredFormat} = 27;
	my $r = $details->('qobuz://9140024.flac');
	is($json->($r->{tracks_loop}), '[{"duration":274.5,"samplerate":96000,"samplesize":24,"type":"flc","url":"qobuz://9140024.flac"}]',
		'trackdetails hi-res: duration (s), samplesize (bits), samplerate (Hz), type flc');
	is($r->{count}, 1, 'trackdetails: count');
	is($r->{status}, 'ok', 'trackdetails: status ok');

	$r = $details->('qobuz://9140024.flac,qobuz://9140026.flac,qobuz://9140025.flac');
	is(join(' ', map { "$_->{samplesize}/$_->{samplerate}" } @{ $r->{tracks_loop} }), '24/96000 24/192000 16/44100', 'trackdetails 24/192: each track its own quality, in the order asked');

	# up to 24/96: 192 kHz tracks play at 96
	$LMSMock::PREFS{preferredFormat} = 7;
	$r = $details->('qobuz://9140026.flac');
	is($r->{tracks_loop}->[0]->{samplerate}, 96000, 'trackdetails 24/96: 192 kHz track at 96000');

	# CD quality: 16/44.1 at most
	$LMSMock::PREFS{preferredFormat} = 6;
	$r = $details->('qobuz://9140024.flac');
	is($r->{tracks_loop}->[0]->{samplesize} . '/' . $r->{tracks_loop}->[0]->{samplerate}, '16/44100', 'trackdetails CD quality: 16/44100');

	# MP3: the second example of the contract
	$LMSMock::PREFS{preferredFormat} = 5;
	$r = $details->('qobuz://9140025.flac');
	is($json->($r->{tracks_loop}), '[{"bitrate":320,"duration":322,"type":"mp3","url":"qobuz://9140025.flac"}]',
		'trackdetails mp3: type mp3, bitrate 320 (kbps), no bits/kHz');

	# a .mp3 URL is mp3 whatever the preference
	$LMSMock::PREFS{preferredFormat} = 27;
	$r = $details->('qobuz://9140024.mp3');
	is($r->{tracks_loop}->[0]->{type}, 'mp3', 'trackdetails: .mp3 URL is mp3');

	# once played, what Qobuz said for the file wins (it may give less than the best quality)
	$LMSMock::CACHE{'fileInfo_9140026_27'} = { format_id => 7, bit_depth => 24, sampling_rate => 88.2, duration => 200 };
	$r = $details->('qobuz://9140026.flac');
	is($r->{tracks_loop}->[0]->{samplerate}, 88200, 'trackdetails: values of the file asked for, when known');

	# unknown or foreign URLs are left out, no error; tracks cached before this version: duration only
	$LMSMock::CACHE{'trackInfo_555'} = { title => 'old', duration => 100 };
	$r = $details->('qobuz://424242.flac,file:///x.flac,https://example.com/a.mp3,qobuz://555.flac');
	is($json->($r->{tracks_loop}), '[{"duration":100,"type":"flc","url":"qobuz://555.flac"}]', 'trackdetails: unknown left out, old cache: no bits/kHz');
	$r = $details->('');
	is($r->{count}, 0, 'trackdetails without urls: count 0');
	ok(!$r->{tracks_loop}, 'trackdetails without urls: no loop');

	# at most 200
	$r = $details->(join(',', ('qobuz://9140024.flac') x 250));
	is($r->{count}, 200, 'trackdetails: at most 200 tracks');

	ok(!@LMSMock::REQUESTS, 'trackdetails: no request to Qobuz');
	$LMSMock::PREFS{preferredFormat} = $format;
}

done_testing();
