#!/usr/bin/perl
# The renderer against a fake LMS player, whose playlist it drives, and
# messages from the Qobuz cloud made up here: what happens when someone uses
# the LMS controls while an app plays on the player (issue #1).
#
#   prove t/

use strict;
use warnings;

use FindBin;
use Test::More;

BEGIN {
	my $root = "$FindBin::Bin/..";

	# Plugins::QobuzConnect::* from this checkout
	unshift @INC, sub {
		my (undef, $file) = @_;
		return unless $file =~ m{^Plugins/QobuzConnect/(\w+\.pm)$};
		open my $fh, '<', "$root/$1" or return;
		return $fh;
	};

	no strict 'refs';
	*{'main::INFOLOG'}  = sub () { 0 };
	*{'main::DEBUGLOG'} = sub () { 0 };

	# modules that only exist inside LMS
	for my $module (qw(JSON::XS::VersionOneAndTwo Slim::Networking::SimpleAsyncHTTP
	                   Slim::Utils::Log Slim::Utils::Prefs Slim::Utils::Timers
	                   Plugins::QobuzConnect::WebSocket)) {
		(my $file = "$module.pm") =~ s{::}{/}g;
		$INC{$file} = __FILE__;
	}
}

# A clock the tests move on.
my $now = 1_000_000;
{
	no warnings 'redefine';
	*Time::HiRes::time = sub () { $now };
}

package JSON::XS::VersionOneAndTwo;
sub import { no strict 'refs'; my $c = caller; *{"${c}::from_json"} = sub { die }; *{"${c}::to_json"} = sub { '{}' }; }

package Slim::Utils::Log;
sub import { no strict 'refs'; *{ caller() . '::logger' } = sub { bless {}, 'FakeLog' }; }

package FakeLog;
sub is_info  { 0 }
sub is_debug { 0 }
sub info  { }
sub debug { }
sub warn  { }
sub error { Test::More::diag("error: $_[1]") }

package Slim::Utils::Prefs;
sub import { no strict 'refs'; *{ caller() . '::preferences' } = sub { bless {}, 'FakePrefs' }; }

package FakePrefs;
sub client { $_[0] }
sub get    { $_[1] eq 'volume' ? 50 : 0 }

package Slim::Utils::Timers;
sub setTimer   { }
sub killTimers { }

package Plugins::QobuzConnect::Plugin;
sub credentials { return ('appid', undef) }
sub activated   { }

# ---- a fake LMS player: a playlist, an index and a play mode ----

package FakePlayer;

sub new {
	bless { playlist => [], index => 0, mode => 'stop', time => 0, updated => 0, commands => [] }, shift;
}

sub name { 'Kitchen' }
sub id   { 'aa:bb:cc:dd:ee:ff' }
sub modelName { 'squeezelite' }
sub controller { $_[0] }
sub playingSongDuration { 240 }
sub currentPlaylistUpdateTime { $_[0]->{updated} }

sub execute {
	my ($self, $cmd) = @_;
	my @c = @$cmd;
	push @{ $self->{commands} }, join(' ', map { ref $_ ? '[' . join(' ', @$_) . ']' : $_ // 'undef' } @c);

	my $pl = $self->{playlist};
	if ($c[0] eq 'playlist') {
		my $op = $c[1];
		$self->{updated}++ if $op =~ /^(?:clear|addtracks|add|play|delete|move|shuffle)$/;

		if    ($op eq 'clear')     { @$pl = (); $self->{index} = 0; $self->{mode} = 'stop' }
		elsif ($op eq 'addtracks') { push @$pl, @{ $c[3] } }
		elsif ($op eq 'add')       { push @$pl, $c[2] }
		elsif ($op eq 'play')      { @$pl = ($c[2]); $self->{index} = 0; $self->{mode} = 'play'; $self->{time} = 0 }
		elsif ($op eq 'index')     { $self->{index} = $c[2]; $self->{mode} = 'play'; $self->{time} = 0 }
		elsif ($op eq 'delete')    { splice @$pl, $c[2], 1; $self->{index}-- if $c[2] < $self->{index} }
		elsif ($op eq 'move')      { my ($t) = splice @$pl, $c[2], 1; splice @$pl, $c[3], 0, $t }
	}
	elsif ($c[0] eq 'pause') { $self->{mode} = $c[1] ? 'pause' : 'play' if $self->{mode} ne 'stop' }
	elsif ($c[0] eq 'play')  { $self->{mode} = 'play' }
	elsif ($c[0] eq 'stop')  { $self->{mode} = 'stop' }
	elsif ($c[0] eq 'time')  { $self->{time} = $c[1] }
}

# what someone does with the LMS controls, which the renderer doesn't see
sub playInLms {
	my ($self, @urls) = @_;
	$self->{playlist} = [@urls];
	$self->{index} = 0;
	$self->{mode} = 'play';
	$self->{time} = 0;
	$self->{updated}++;
}

sub url { $_[0]->{playlist}->[ $_[0]->{index} ] }

package Slim::Player::Source;
sub playingSongIndex { $_[0]->{index} }
sub playmode         { $_[0]->{mode} }
sub songTime         { $_[0]->{time} }

package Slim::Player::Playlist;
sub url   { $_[0]->{playlist}->[ $_[1] ] }
sub count { scalar @{ $_[0]->{playlist} } }

# ---- the tests ----

package main;

require Plugins::QobuzConnect::Renderer;
Plugins::QobuzConnect::Messages->import;

my $VERSION = { major => 1, minor => 0 };

# the album an app plays: three tracks
my @ALBUM = map { { queue_item_id => $_ - 1, track_id => 1000 + $_ } } 1 .. 3;
my @ALBUM_URLS = map { "qobuz://$_->{track_id}.flac" } @ALBUM;

my @LOCAL = ('file:///music/local/01.flac', 'file:///music/local/02.flac');
my @OTHER = ('qobuz://2001.flac', 'qobuz://2002.flac', 'qobuz://2003.flac');

# A player an app plays the album on, at its second track, 30 s in. Our own
# changes to the LMS playlist are long done.
sub setup {
	my $player = FakePlayer->new;
	my $renderer = Plugins::QobuzConnect::Renderer->new($player, 1234, '0.1.1');
	$renderer->{urls}->{ $_->{track_id} } = "qobuz://$_->{track_id}.flac" for @ALBUM;

	my @sent;
	{
		no warnings 'redefine';
		*Plugins::QobuzConnect::Renderer::_send = sub { shift; push @sent, @_ };
	}

	my $t = { player => $player, renderer => $renderer, sent => \@sent };

	app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@ALBUM });
	app($t, MSG_SET_ACTIVE(), { active => 1 });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_position => 30_000,
	                            current_track => $ALBUM[1], next_track => $ALBUM[2], queue_version => $VERSION });
	later($t);
	$player->{time} = 45;
	later($t);

	@sent = ();
	$player->{commands} = [];
	return $t;
}

sub app {
	my ($t, $type, $body) = @_;
	$t->{renderer}->_handle(Plugins::QobuzConnect::Messages->message($type, $body));
}

# a few seconds on, and the renderer's look at the player
sub later {
	my ($t) = @_;
	$now += 5;
	$t->{renderer}->_poll;
}

sub reported {
	my ($t) = @_;
	my ($state) = map { $_->{rndr_srvr_state_updated}->{state} }
		grep { $_->{message_type} == MSG_RNDR_STATE_UPDATED() } reverse @{ $t->{sent} };
	return $state;
}

sub sentOfType {
	my ($t, $type) = @_;
	return grep { $_->{message_type} == $type } @{ $t->{sent} };
}

subtest 'the app plays on the player' => sub {
	my $t = setup();
	is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, 'LMS holds the queue');
	is($t->{player}->url, $ALBUM_URLS[1], 'at the second track');

	later($t);
	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [], 'our own changes are not sent back as a new queue');
	is_deeply($t->{player}->{commands}, [], 'nor do they make us step aside');
};

subtest 'LMS plays something else: the app shows the queue paused' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	my $state = reported($t);
	is($state->{playing_state}, PLAYING_PAUSED(), 'paused');
	is($state->{current_queue_item_id}, 1, 'at the track it played');
	is($state->{current_position}->{value}, 45_000, 'where it was');
	is($t->{player}->url, $LOCAL[0], 'LMS plays on');
};

subtest 'play in the app brings the queue back (issue #1)' => sub {
	for my $play (
		[ 'just play', { playing_state => PLAYING_PLAYING() } ],
		[ 'play with the track', { playing_state => PLAYING_PLAYING(), current_track => $ALBUM[1], next_track => $ALBUM[2] } ],
	) {
		my ($name, $body) = @$play;
		my $t = setup();
		$t->{player}->playInLms(@LOCAL);
		later($t);

		app($t, MSG_SET_STATE(), { %$body, queue_version => $VERSION });

		is_deeply($t->{player}->{playlist}, \@ALBUM_URLS, "$name: LMS holds the queue again");
		is($t->{player}->url, $ALBUM_URLS[1], "$name: at the track it played");
		is($t->{player}->{time}, 45, "$name: where it was");
		is($t->{player}->{mode}, 'play', "$name: playing");
		is(reported($t)->{playing_state}, PLAYING_PLAYING(), "$name: the app is told");

		later($t);
		is($t->{player}->url, $ALBUM_URLS[1], "$name: and that is not taken for another change in LMS");
	}
};

subtest 'picking a track in the app brings the queue back at that track' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_track => $ALBUM[2], queue_version => $VERSION });

	is($t->{player}->url, $ALBUM_URLS[2], 'the picked track');
	is($t->{player}->{time}, 0, 'from its start');
	is($t->{player}->{mode}, 'play', 'playing');
};

subtest 'pause, stop and seek in the app leave LMS alone' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);
	$t->{player}->{commands} = [];

	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PAUSED() });
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_STOPPED() });
	app($t, MSG_SET_STATE(), { current_position => 10_000 });

	is_deeply($t->{player}->{commands}, [], 'no LMS commands');
	is($t->{player}->url, $LOCAL[0], 'LMS plays on');
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app still shows the queue paused');
};

subtest 'switching the app to another device leaves what LMS plays instead' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	app($t, MSG_SET_ACTIVE(), { active => 0 });

	is($t->{player}->{mode}, 'play', 'still playing');
};

subtest 'switching away while the queue plays pauses it, as before' => sub {
	my $t = setup();
	app($t, MSG_SET_ACTIVE(), { active => 0 });
	is($t->{player}->{mode}, 'pause', 'paused');
};

subtest 'loading new tracks in the app takes the player back' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);

	my @new = map { { queue_item_id => $_ - 1, track_id => 3000 + $_ } } 1 .. 2;
	$t->{renderer}->{urls}->{ $_->{track_id} } = "qobuz://$_->{track_id}.flac" for @new;

	app($t, MSG_QUEUE_TRACKS_LOADED(), { queue_version => $VERSION, tracks => \@new, queue_position => 1, action_uuid => 'theirs' });
	app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@new });

	is_deeply($t->{player}->{playlist}, [ 'qobuz://3001.flac', 'qobuz://3002.flac' ], 'LMS holds the new queue');
	is($t->{player}->url, 'qobuz://3002.flac', 'at the track it was loaded at');
	is($t->{player}->{mode}, 'play', 'playing');
};

subtest 'other Qobuz tracks in LMS become the app\'s queue' => sub {
	my $t = setup();
	$t->{player}->playInLms(@OTHER);
	$t->{player}->{index} = 1;
	later($t);

	my ($load) = map { $_->{ctrl_srvr_queue_load_tracks} } sentOfType($t, MSG_QUEUE_LOAD_TRACKS());
	ok($load, 'the playlist is sent to the apps');
	is_deeply($load->{track_ids}, [ 2001, 2002, 2003 ], 'its tracks');
	is($load->{queue_position}, 1, 'at the track LMS plays');

	# the cloud loads it, for every app and for us
	my @queue = map { { queue_item_id => $_ + 10, track_id => 2001 + $_ } } 0 .. 2;
	app($t, MSG_QUEUE_TRACKS_LOADED(), { queue_version => $VERSION, tracks => \@queue,
	                                      queue_position => 1, action_uuid => $load->{action_uuid} });
	app($t, MSG_QUEUE_STATE(), { queue_version => $VERSION, tracks => \@queue });

	is_deeply($t->{player}->{commands}, [], 'LMS is left as it is');
	my $state = reported($t);
	is($state->{playing_state}, PLAYING_PLAYING(), 'the app shows it playing');
	is($state->{current_queue_item_id}, 11, 'the track LMS plays');

	later($t);
	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [ { message_type => MSG_QUEUE_LOAD_TRACKS(), ctrl_srvr_queue_load_tracks => $load } ],
		'sent once');

	# and from there on, the app controls it as any queue
	app($t, MSG_SET_STATE(), { playing_state => PLAYING_PLAYING(), current_track => $queue[2], queue_version => $VERSION });
	is($t->{player}->url, 'qobuz://2003.flac', 'picking a track in the app plays it in LMS');
	is_deeply($t->{player}->{playlist}, \@OTHER, 'from the same playlist');
};

subtest 'from something else back to Qobuz tracks, the app follows again' => sub {
	my $t = setup();
	$t->{player}->playInLms(@LOCAL);
	later($t);
	$t->{player}->playInLms(@OTHER);
	later($t);

	my ($load) = map { $_->{ctrl_srvr_queue_load_tracks} } sentOfType($t, MSG_QUEUE_LOAD_TRACKS());
	is_deeply($load && $load->{track_ids}, [ 2001, 2002, 2003 ], 'the Qobuz tracks are sent to the apps');
};

subtest 'a playlist with other tracks among the Qobuz ones is something else' => sub {
	my $t = setup();
	$t->{player}->playInLms($OTHER[0], $LOCAL[0]);
	later($t);

	is_deeply([ sentOfType($t, MSG_QUEUE_LOAD_TRACKS()) ], [], 'nothing is sent to the apps');
	is(reported($t)->{playing_state}, PLAYING_PAUSED(), 'the app shows the queue paused');
};

done_testing;
