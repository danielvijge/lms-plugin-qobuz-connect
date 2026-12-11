package Plugins::QobuzConnect::Renderer;

# One LMS player as a Qobuz Connect device. It joins the Qobuz Connect
# session of the account the Qobuz plugin assigns to the player; when an app
# picks it, the Connect queue is copied into the player's playlist, in play
# order, and LMS plays it like any other Qobuz playlist. App commands become
# LMS commands, and we report whichever queue item LMS is playing.

use strict;

use Digest::MD5 qw(md5);
use JSON::XS::VersionOneAndTwo;
use Scalar::Util qw(weaken);
use Time::HiRes;

use Slim::Networking::SimpleAsyncHTTP;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::QobuzConnect::Messages;
use Plugins::QobuzConnect::WebSocket;

use constant M => 'Plugins::QobuzConnect::Messages';

use constant API_URL => 'https://www.qobuz.com/api.json/0.2/';

# seconds between connection attempts; a connection that lasted starts over
use constant BACKOFF => (0.1, 0.2, 0.5, 1, 2, 5, 10, 20);
use constant STABLE  => 40;
use constant REJECTED_RETRY => 300;

# Controllers extrapolate the position, so a steady state needs few reports.
use constant REPORT_EVERY => 5;
# LMS needs a moment to start a track; until then it still shows the old one.
use constant LOAD_GRACE => 3;
use constant TRACKS_PER_REQUEST => 50;

my $log = logger('plugin.qobuzconnect');
my $serverPrefs = preferences('server');

sub new {
	my ($class, $client, $userId, $version) = @_;

	my $self = bless {
		client  => $client,
		userId  => $userId,
		version => $version,
		status  => 'connecting',
		attempt => 0,
		frameId => 0,
		batchId => 0,
		# Qobuz track id => LMS url, '' if the track can't be played
		urls    => {},
		tasks   => [],
	}, $class;
	weaken($self->{client});

	$self->_resetQueue;
	$self->_connect;

	return $self;
}

sub stop {
	my ($self) = @_;

	$self->{stopped} = 1;
	Slim::Utils::Timers::killTimers($self, \&_connect);
	Slim::Utils::Timers::killTimers($self, \&_poll);
	$self->{ws}->close if $self->{ws};
	delete $self->{ws};
	$self->{tasks} = [];
}

# connecting, ready (visible in the apps), active (an app plays on it),
# or rejected (Qobuz refused the account, or it is gone)
sub status { $_[0]->{status} }

sub userId { $_[0]->{userId} }

sub _name {
	my ($self) = @_;
	return $self->{client} ? $self->{client}->name : '?';
}


# ---- the connection ----

# The Qobuz API mints a Connect token for the player's account before every
# connection; the cloud serves one socket per token.
sub _connect {
	my ($self) = @_;

	return if $self->{stopped} || !$self->{client};

	my ($appId, $token) = Plugins::QobuzConnect::Plugin::credentials($self->{userId});
	if (!$token) {
		$self->{status} = 'rejected';
		return $self->_retry(REJECTED_RETRY);
	}

	my $weak = $self;
	weaken($weak);

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			return unless $weak && !$weak->{stopped};

			my $result = eval { from_json($http->content) };
			my $qws = $result && $result->{jwt_qws};

			if (!$qws || !$qws->{jwt} || !$qws->{endpoint}) {
				$log->warn($weak->_name . ': unexpected Qobuz Connect token response');
				return $weak->_retry;
			}

			$weak->_open($qws->{endpoint}, $qws->{jwt});
		},
		sub {
			my ($http, $error) = @_;
			return unless $weak && !$weak->{stopped};

			$log->warn($weak->_name . ": no Qobuz Connect token: $error");

			if ($error =~ /^40[13]\b/) {
				$weak->{status} = 'rejected';
				return $weak->_retry(REJECTED_RETRY);
			}
			$weak->_retry;
		},
		{ timeout => 15 },
	)->post(
		API_URL . 'qws/createToken',
		'X-App-Id'          => $appId,
		'X-User-Auth-Token' => $token,
		'Content-Type'      => 'application/x-www-form-urlencoded',
		'jwt=jwt_qws',
	);
}

sub _open {
	my ($self, $endpoint, $jwt) = @_;

	my $weak = $self;
	weaken($weak);

	$self->{ws} = Plugins::QobuzConnect::WebSocket->new(
		url       => $endpoint,
		onOpen    => sub { $weak && $weak->_opened($jwt) },
		onMessage => sub { $weak && $weak->_receive(shift) },
		onClose   => sub { $weak && $weak->_closed(shift) },
	);
}

sub _opened {
	my ($self, $jwt) = @_;

	$self->{openedAt} = time();
	$self->{ws}->send(M->encodeFrames(
		M->authenticate(++$self->{frameId}, $jwt),
		M->subscribe(++$self->{frameId}),
	));

	$self->_send(M->message(MSG_JOIN_SESSION, {
		session_uuid => $self->{sessionUuid},
		device_info  => $self->_deviceInfo,
	}));
}

sub _closed {
	my ($self, $reason, $delay) = @_;

	delete $self->{ws};
	return if $self->{stopped};

	$log->warn($self->_name . ": Qobuz Connect connection lost: $reason");

	$self->_deactivate;
	$self->{rendererId} = undef;
	$self->{status} = 'connecting';
	$self->{tasks} = [];
	$self->{attempt} = 0 if $self->{openedAt} && time() - $self->{openedAt} >= STABLE;
	$self->{openedAt} = undef;

	$self->_retry($delay);
}

sub _retry {
	my ($self, $delay) = @_;

	return if $self->{stopped};

	my @backoff = BACKOFF;
	$delay //= $backoff[ $self->{attempt} < @backoff ? $self->{attempt} : -1 ];
	$self->{attempt}++;

	Slim::Utils::Timers::killTimers($self, \&_connect);
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + $delay, \&_connect);
}

sub _send {
	my ($self, @messages) = @_;

	return unless $self->{ws} && $self->{ws}->isOpen;
	$self->{ws}->send(M->encodeFrames(M->payload(++$self->{frameId}, ++$self->{batchId}, @messages)));
}

sub _receive {
	my ($self, $bytes) = @_;

	my @frames = eval { M->decodeFrames($bytes) };
	if ($@) {
		$log->warn($self->_name . ": dropping an undecodable message: $@");
		return;
	}

	for my $frame (@frames) {
		my ($kind, $body) = @$frame;

		if ($kind == FRAME_PAYLOAD) {
			my @messages = eval { M->messages($body) };
			$log->warn($self->_name . ": dropping an undecodable payload: $@") if $@;
			$self->_handle($_) for @messages;
		}
		elsif ($kind == FRAME_DISCONNECT) {
			$self->{ws}->close if $self->{ws};
			return $self->_closed('the server disconnected us', $body->{reconnect} ? undef : REJECTED_RETRY);
		}
		elsif ($kind == FRAME_ERROR) {
			$log->warn($self->_name . ': the Qobuz Connect server reported an error');
		}

		return if !$self->{ws} || $self->{stopped};
	}
}

sub _handle {
	my ($self, $message) = @_;

	my $type = $message->{message_type} || 0;
	my $body = M->body($message) || {};

	main::DEBUGLOG && $log->is_debug && $log->debug($self->_name . ": message $type " . Data::Dump::dump($body));

	if ($type == MSG_ADD_RENDERER) {
		my $info = $body->{device_info} || {};
		if (($info->{device_uuid} || '') eq $self->_deviceUuid) {
			$self->{rendererId} = $body->{renderer_id};
			$self->{status} = 'ready';
			$self->{attempt} = 0;
			main::INFOLOG && $log->is_info && $log->info($self->_name . ": registered as renderer $body->{renderer_id}");
		}
	}
	elsif ($type == MSG_SESSION_STATE) {
		$self->{sessionUuid} = $body->{session_uuid};
		$self->{queueVersion} = $body->{queue_version};
		$self->_askQueueState;
	}
	elsif ($type == MSG_ACTIVE_RENDERER_CHANGED) {
		# another device took over
		$self->_deactivate if ($body->{value} // -1) != ($self->{rendererId} // -2);
	}
	elsif ($type == MSG_ERROR) {
		$log->warn($self->_name . ": Qobuz Connect error $body->{code}: $body->{message}");
	}
	elsif ($type == MSG_QUEUE_STATE) {
		$self->{queueVersion} = $body->{queue_version} if $body->{queue_version};
		$self->_enqueue(sub { $self->_queueState($body, @_) });
	}
	elsif ($type == MSG_QUEUE_TRACKS_LOADED) {
		# Something new to play: the renderer is expected to start it at
		# queue_position on its own, once it has the new queue.
		$self->{queueVersion} = $body->{queue_version} if $body->{queue_version};
		my $start = ($body->{tracks} || [])->[ $body->{queue_position} || 0 ];
		$self->{startAt} = $start;
		$self->_askQueueState;
	}
	elsif (M->isQueueChange($type)) {
		# every other queue change is easier to take from a fresh full queue
		$self->{queueVersion} = $body->{queue_version} if $body->{queue_version};
		$self->_askQueueState;
	}
	elsif ($type >= MSG_SET_STATE && $type <= MSG_MUTE_VOLUME) {
		$self->{queueVersion} = $body->{queue_version} if $type == MSG_SET_STATE && $body->{queue_version};
		$self->_enqueue(sub { $self->_command($type, $body, @_) });
	}
}

# Commands and queue states are handled one at a time, as loading tracks
# into LMS waits for their metadata.
sub _enqueue {
	my ($self, $task) = @_;
	push @{ $self->{tasks} }, $task;
	$self->_runTasks;
}

sub _runTasks {
	my ($self) = @_;

	return if $self->{busy};
	my $task = shift @{ $self->{tasks} } or return;

	$self->{busy} = 1;

	my $weak = $self;
	weaken($weak);

	eval {
		$task->(sub {
			return unless $weak;
			$weak->{busy} = 0;
			$weak->_runTasks;
		});
	};

	if ($@) {
		$log->error($self->_name . ": $@");
		$self->{busy} = 0;
		$self->_runTasks;
	}
}

sub _askQueueState {
	my ($self) = @_;

	$self->_send(M->message(MSG_ASK_FOR_QUEUE_STATE, {
		queue_version_ref => $self->{queueVersion},
		action_uuid       => _randomUuid(),
	}));
}

sub _report {
	my ($self, $type, $body) = @_;
	$self->_send(M->message($type, $body));
}


# ---- the bridge to the LMS player ----

sub _command {
	my ($self, $type, $body, $done) = @_;

	my $client = $self->{client} or return $done->();

	if ($type == MSG_SET_ACTIVE) {
		return $self->_activate($done) if $body->{active};
		# only if it plays for us, not for another account that took over
		if ($self->{active}) {
			$self->_deactivate;
			$client->execute(['pause', 1]) if $self->_status->{playing} == PLAYING_PLAYING;
		}
		return $done->();
	}

	return $done->() unless $self->{active};

	if ($type == MSG_SET_STATE) {
		return $self->_setState($body, sub {
			$self->_reportState(1);
			$done->();
		});
	}

	if ($type == MSG_SET_VOLUME) {
		if (defined $body->{volume}) {
			$client->execute(['mixer', 'volume', $body->{volume} > 100 ? 100 : $body->{volume}]);
		}
		elsif (defined $body->{volume_delta}) {
			$client->execute(['mixer', 'volume', sprintf('%+d', $body->{volume_delta})]);
		}
		$self->_reportVolume;
	}
	elsif ($type == MSG_MUTE_VOLUME) {
		$client->execute(['mixer', 'muting', $body->{value} ? 1 : 0]);
		$self->_report(MSG_RNDR_VOLUME_MUTED, { value => $body->{value} ? 1 : 0 });
	}
	elsif ($type == MSG_SET_LOOP_MODE) {
		my $mode = $body->{value} || 0;
		my $repeat = $mode == LOOP_REPEAT_ONE ? 1 : $mode == LOOP_REPEAT_ALL ? 2 : 0;
		$client->execute(['playlist', 'repeat', $repeat]);
	}
	elsif ($type == MSG_SET_SHUFFLE_MODE) {
		$self->_askQueueState;
	}

	$done->();
}

sub _activate {
	my ($self, $done) = @_;

	$self->{active} = 1;
	$self->{status} = 'active';
	main::INFOLOG && $log->is_info && $log->info($self->_name . ': picked in a Qobuz app');

	# streams and play history go to the account that picked the player
	Plugins::QobuzConnect::Plugin::activated($self->{client}, $self);

	$self->_reportVolume;
	$self->_report(MSG_RNDR_VOLUME_MUTED, { value => 0 });
	$self->_report(MSG_RNDR_MAX_AUDIO_QUALITY_CHANGED, {
		max_audio_quality => QUALITY_HIRES_LEVEL3,
		network_type      => NETWORK_WIFI,
	});

	$self->_mirror(sub {
		$self->_reportState(1);
		$self->_poll;
		$done->();
	});
}

# Another account picked the player: we no longer play.
sub yield {
	my ($self) = @_;

	return unless $self->{active};

	main::INFOLOG && $log->is_info && $log->info($self->_name . ': another account took over');

	$self->_report(MSG_RNDR_STATE_UPDATED, { state => {
		playing_state    => PLAYING_STOPPED,
		buffer_state     => BUFFER_OK,
		current_position => { timestamp => M->nowMs, value => 0 },
		duration         => 0,
		queue_version    => $self->{queueVersion},
		current_queue_item_id => $self->{current} ? $self->{current}->{queue_item_id} : -1,
		next_queue_item_id    => -1,
	} });
	$self->_deactivate;
}

sub _deactivate {
	my ($self) = @_;

	return unless $self->{active};

	$self->{active} = 0;
	$self->{status} = 'ready' if $self->{status} eq 'active';
	Slim::Utils::Timers::killTimers($self, \&_poll);
	$self->_resetQueue;
}

sub _resetQueue {
	my ($self) = @_;

	$self->{queue}    = [];
	$self->{autoplay} = [];
	$self->{autoplayReached} = 0;
	$self->{order}    = [];
	$self->{mirrored} = undef;
	$self->{current}  = undef;
	$self->{next}     = undef;
	$self->{startAt}  = undef;
	$self->{reported} = undef;
	$self->{loadedAt} = undef;
}

sub _queueState {
	my ($self, $state, $done) = @_;

	($self->{queue}, $self->{autoplay}) = _playOrder($state);
	$self->{autoplayReached} = 0;

	# A new queue numbers its items from 0 again: forget tracks of the old
	# one, even if their item ids still exist.
	my @all = (@{ $self->{queue} }, @{ $self->{autoplay} });
	for my $key ('current', 'next') {
		my $track = $self->{$key} or next;
		$self->{$key} = undef unless grep { _same($_, $track) } @all;
	}
	$self->_reach($_) for grep { $_ } $self->{current}, $self->{next};
	$self->_updateOrder;

	main::INFOLOG && $log->is_info && $log->info(sprintf('%s: queue of %d tracks, %d autoplay',
		$self->_name, scalar @{ $self->{queue} }, scalar @{ $self->{autoplay} }));

	return $done->() unless $self->{active};

	$self->_mirror(sub {
		$self->_startLoaded;
		$done->();
	});
}

# A track means jump to it; otherwise the position is a seek and the playing
# state a play or pause. A negative queue item id means stop.
sub _setState {
	my ($self, $state, $done) = @_;

	my $current = $state->{current_track};
	my $next    = $state->{next_track};

	$self->{startAt} = undef if $current;

	# Moving on into autoplay tracks brings them into LMS.
	my $before = @{ $self->{order} };
	$self->_reach($_) for grep { $_ } $current, $next;
	$self->_updateOrder;

	my $apply = sub { $self->_applyState($state, $done) };

	if (@{ $self->{order} } != $before && $self->{mirrored}) {
		return $self->_mirror($apply);
	}
	$apply->();
}

sub _applyState {
	my ($self, $state, $done) = @_;

	my $client  = $self->{client} or return $done->();
	my $current = $state->{current_track};
	my $next    = $state->{next_track};
	my $playing = $state->{playing_state} || 0;

	if ($current && $current->{queue_item_id} < 0) {
		$client->execute(['stop']);
		$self->{current} = $self->{next} = undef;
		return $done->();
	}

	if ($current && !($self->{current} && _same($self->{current}, $current))) {
		my $started = sub {
			$self->_seek($state->{current_position}) if $state->{current_position};
			$client->execute(['pause', 1]) if $playing == PLAYING_PAUSED;
			$self->{current}  = $current;
			$self->{next}     = $next;
			$self->{loadedAt} = Time::HiRes::time();
			$done->();
		};

		my $index = $self->_mirroredIndex($current);
		if (defined $index) {
			$client->execute(['playlist', 'index', $index]);
			return $started->();
		}

		# not in LMS yet: play it with the next track behind, until the queue arrives
		return $self->_loadPair($current, $next, sub {
			$self->_askQueueState;
			$started->();
		});
	}

	my $rest = sub {
		$self->_seek($state->{current_position}) if defined $state->{current_position};

		my $mode = $self->_status->{playing};
		if ($playing == PLAYING_PLAYING && $mode != PLAYING_PLAYING) {
			$client->execute($mode == PLAYING_PAUSED ? ['pause', 0] : ['play']);
		}
		elsif ($playing == PLAYING_PAUSED && $mode == PLAYING_PLAYING) {
			$client->execute(['pause', 1]);
		}
		elsif ($playing == PLAYING_STOPPED && $mode != PLAYING_STOPPED) {
			$client->execute(['stop']);
		}
		$done->();
	};

	return $self->_setNext($next, $rest) if $next && !$self->{mirrored};
	$rest->();
}

# Seeks unless LMS is there already: apps send the position with every
# play and pause.
sub _seek {
	my ($self, $ms) = @_;

	my $seconds = $ms / 1000;
	my $now = Slim::Player::Source::songTime($self->{client}) || 0;
	return if abs($now - $seconds) < 1.5;

	$self->{client}->execute(['time', $seconds]);
}

# Makes the LMS playlist a copy of the playable tracks in `order`. A track
# LMS is playing for us stays where it is, so playback isn't interrupted.
sub _mirror {
	my ($self, $cb) = @_;

	my @order = @{ $self->{order} };
	return $cb->() unless @order && $self->{client};

	$self->_resolve([ map { $_->{track_id} } @order ], sub {
		my $client = $self->{client} or return $cb->();

		my @want = grep { $self->{urls}->{ $_->{track_id} } } @order;
		my $mirrored = $self->{mirrored};

		return $cb->() if $mirrored && _key($mirrored) eq _key(\@want);

		$client->execute(['playlist', 'shuffle', 0]) if $serverPrefs->client($client)->get('shuffle');

		my @urls = map { $self->{urls}->{ $_->{track_id} } } @want;
		my $keep = $self->{current} && _indexOf(\@want, $self->{current});

		if ($mirrored && @$mirrored && @$mirrored <= @want && _key($mirrored) eq _key([ @want[0 .. $#$mirrored] ])) {
			_add($client, [ @urls[scalar @$mirrored .. $#urls] ]);
		}
		elsif (defined $keep && $self->_isPlaying($urls[$keep])) {
			_rebuildAround($client, \@urls, $keep);
		}
		else {
			$client->execute(['playlist', 'clear']);
			_add($client, \@urls);
		}

		main::INFOLOG && $log->is_info && $log->info(sprintf('%s: %d tracks in the playlist', $self->_name, scalar @want));
		$self->{mirrored} = \@want;
		$cb->();
	});
}

# Starts a queue an app just loaded, once LMS holds it.
sub _startLoaded {
	my ($self) = @_;

	my $start = $self->{startAt} or return;
	return unless $self->{mirrored} && $self->{client};

	$self->{startAt} = undef;

	my $index = _indexOf($self->{mirrored}, $start);
	return unless defined $index;

	$self->{client}->execute(['playlist', 'index', $index]);
	$self->{current}  = $self->{mirrored}->[$index];
	$self->{next}     = $self->{mirrored}->[$index + 1];
	$self->{loadedAt} = Time::HiRes::time();
	$self->_reportState(1);
}

# Until the queue arrives: play `track`, with `next` queued behind it.
sub _loadPair {
	my ($self, $track, $next, $cb) = @_;

	my @tracks = grep { $_ } $track, $next;

	$self->_resolve([ map { $_->{track_id} } @tracks ], sub {
		my $client = $self->{client} or return $cb->();
		my ($url, $nextUrl) = map { $self->{urls}->{ $_->{track_id} } } @tracks;

		$client->execute(['playlist', 'play', $url]) if $url;
		$client->execute(['playlist', 'add', $nextUrl]) if $nextUrl;
		$self->{mirrored} = undef;
		$cb->();
	});
}

# Replaces whatever follows the current track in the LMS playlist.
sub _setNext {
	my ($self, $next, $cb) = @_;

	return $cb->() if $self->{next} && _same($self->{next}, $next);

	$self->_resolve([ $next->{track_id} ], sub {
		my $client = $self->{client} or return $cb->();
		my $url = $self->{urls}->{ $next->{track_id} };

		my $status = $self->_status;
		$client->execute(['playlist', 'delete', $_]) for reverse($status->{index} + 1 .. $status->{count} - 1);
		$client->execute(['playlist', 'add', $url]) if $url;
		$self->{next} = $next;
		$cb->();
	});
}

# Notes that the apps moved on to `track`; if it is an autoplay track, it and
# the ones before it belong into LMS now. Adding all of them would turn every
# album into fifty tracks.
sub _reach {
	my ($self, $track) = @_;

	my $at = _indexOf($self->{autoplay}, $track);
	$self->{autoplayReached} = $at + 1 if defined $at && $at + 1 > $self->{autoplayReached};
}

sub _updateOrder {
	my ($self) = @_;

	my @reached = @{ $self->{autoplay} }[0 .. $self->{autoplayReached} - 1];
	$self->{order} = [ @{ $self->{queue} }, @reached ];
}

sub _poll {
	my ($self) = @_;

	Slim::Utils::Timers::killTimers($self, \&_poll);
	return unless $self->{active};

	$self->_reportState(0) unless $self->{busy};
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + 1, \&_poll);
}

# Reports the player's state when it changed, and every few seconds while
# playing. Follows LMS when it moves on, or when someone picks another
# track of the queue in LMS.
sub _reportState {
	my ($self, $force) = @_;

	return unless $self->{client};

	my $status = $self->_status;
	$self->_follow($status);

	my $current = $self->{current};
	my $loading = $self->{loadedAt} && Time::HiRes::time() - $self->{loadedAt} < LOAD_GRACE;
	my $ours    = defined $status->{trackId} && $current && $status->{trackId} == $current->{track_id};
	my $playing = $ours || $loading ? $status->{playing} : PLAYING_STOPPED;

	if (($self->{volume} // -1) != $status->{volume}) {
		$self->_reportVolume($status->{volume});
	}

	my $last = $self->{reported};
	my $currentId = $current ? $current->{queue_item_id} : -1;
	my $due = !$last
		|| $last->{playing} != $playing
		|| $last->{current} != $currentId
		|| ($playing == PLAYING_PLAYING && Time::HiRes::time() - $last->{at} >= REPORT_EVERY);

	return unless $force || $due;

	$self->_report(MSG_RNDR_STATE_UPDATED, { state => {
		playing_state    => $playing,
		buffer_state     => $loading && !$ours ? BUFFER_BUFFERING : BUFFER_OK,
		current_position => { timestamp => M->nowMs, value => $ours ? int($status->{time} * 1000) : 0 },
		duration         => $ours ? int($status->{duration} * 1000) : 0,
		queue_version    => $self->{queueVersion},
		current_queue_item_id => $currentId,
		next_queue_item_id    => $self->{next} ? $self->{next}->{queue_item_id} : -1,
	} });

	$self->{reported} = { playing => $playing, current => $currentId, at => Time::HiRes::time() };
}

# Works out which queue item LMS is playing.
sub _follow {
	my ($self, $status) = @_;

	return if $self->{loadedAt} && Time::HiRes::time() - $self->{loadedAt} < LOAD_GRACE;

	my $trackId = $status->{trackId} // return;

	if (my $mirrored = $self->{mirrored}) {
		my $at = $mirrored->[ $status->{index} ] && $mirrored->[ $status->{index} ]->{track_id} == $trackId
			? $status->{index}
			: (grep { $mirrored->[$_]->{track_id} == $trackId } 0 .. $#$mirrored)[0];

		if (defined $at) {
			$self->{current} = $mirrored->[$at];
			$self->{next}    = $mirrored->[$at + 1];
		}
	}
	elsif ($self->{next} && $self->{next}->{track_id} == $trackId
		&& !($self->{current} && $self->{current}->{track_id} == $trackId))
	{
		$self->{current} = delete $self->{next};
	}
}

sub _reportVolume {
	my ($self, $volume) = @_;

	$volume //= $self->_status->{volume};
	$self->{volume} = $volume;
	$self->_report(MSG_RNDR_VOLUME_CHANGED, { volume => $volume });
}

sub _status {
	my ($self) = @_;

	my $client = $self->{client};
	my $index  = Slim::Player::Source::playingSongIndex($client) || 0;
	my $url    = Slim::Player::Playlist::url($client, $index) || '';
	my $mode   = Slim::Player::Source::playmode($client) || 'stop';
	my $volume = $serverPrefs->client($client)->get('volume') || 0;

	my ($trackId) = $url =~ m{^qobuz://(\d+)};

	return {
		playing  => $mode eq 'play' ? PLAYING_PLAYING : $mode eq 'pause' ? PLAYING_PAUSED : PLAYING_STOPPED,
		time     => Slim::Player::Source::songTime($client) || 0,
		duration => $client->controller->playingSongDuration || 0,
		trackId  => $trackId,
		index    => $index,
		count    => Slim::Player::Playlist::count($client),
		volume   => abs(int($volume)),
	};
}

sub _isPlaying {
	my ($self, $url) = @_;
	my $client = $self->{client};
	return (Slim::Player::Playlist::url($client, Slim::Player::Source::playingSongIndex($client)) || '') eq $url;
}

sub _mirroredIndex {
	my ($self, $track) = @_;
	return unless $self->{mirrored};
	return _indexOf($self->{mirrored}, $track);
}

# Looks up the LMS urls of tracks, and has the Qobuz plugin cache their
# metadata, which is where the playlist gets titles and covers from.
sub _resolve {
	my ($self, $trackIds, $cb) = @_;

	my %seen;
	my @missing = grep { !exists $self->{urls}->{$_} && !$seen{$_}++ } @$trackIds;
	return $cb->() unless @missing;

	my @chunk = splice @missing, 0, TRACKS_PER_REQUEST;
	my ($appId, $token) = Plugins::QobuzConnect::Plugin::credentials($self->{userId});

	my $weak = $self;
	weaken($weak);

	my $fallback = sub {
		return unless $weak;
		# without metadata, but still playable
		$weak->{urls}->{$_} //= "qobuz://$_.flac" for @chunk;
		$weak->_resolve($trackIds, $cb);
	};

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			return unless $weak;

			my $result = eval { from_json($http->content) };
			my $items = $result && $result->{tracks} && $result->{tracks}->{items};
			if (!$items) {
				$log->warn($weak->_name . ': track/getList failed: ' . ($@ || $http->code));
				return $fallback->();
			}

			my $playable = Plugins::Qobuz::API::Common::_precacheTracks($items);
			$weak->{urls}->{$_} = '' for @chunk;
			$weak->{urls}->{ $_->{id} } = Plugins::Qobuz::API::Common->getUrl($weak->{client}, $_) for @$playable;

			$weak->_resolve($trackIds, $cb);
		},
		sub {
			$log->warn('track/getList failed: ' . $_[1]);
			$fallback->();
		},
		{ timeout => 15 },
	)->post(
		API_URL . "track/getList?app_id=$appId",
		'Content-Type'      => 'application/json',
		'X-App-Id'          => $appId,
		'X-User-Auth-Token' => $token,
		to_json({ tracks_id => [ map { $_ + 0 } @chunk ] }),
	);
}

sub _deviceInfo {
	my ($self) = @_;

	my $client = $self->{client};

	return {
		device_uuid   => $self->_deviceUuid,
		friendly_name => $client->name,
		brand         => 'Lyrion',
		model         => $client->modelName || 'Music Server player',
		serial_number => '',
		type          => DEVICE_SPEAKER,
		capabilities  => {
			min_audio_quality     => QUALITY_MP3,
			max_audio_quality     => QUALITY_HIRES_LEVEL3,
			volume_remote_control => VOLUME_REMOTE_CONTROL_ALLOWED,
		},
		software_version => $self->{version},
	};
}

# Stable per player, so the apps recognise the device after a restart.
sub _deviceUuid {
	my ($self) = @_;
	return md5('qobuz-connect-lms:' . ($self->{client} ? $self->{client}->id : ''));
}

sub _randomUuid {
	return pack(q(C*), map { int(rand(256)) } 1 .. 16);
}

sub _add {
	my ($client, $urls) = @_;
	$client->execute(['playlist', 'addtracks', 'listref', $urls]) if @$urls;
}

sub _rebuildAround {
	my ($client, $urls, $keep) = @_;

	my $current = Slim::Player::Source::playingSongIndex($client);
	my $count   = Slim::Player::Playlist::count($client);

	$client->execute(['playlist', 'delete', $_]) for reverse($current + 1 .. $count - 1);
	$client->execute(['playlist', 'delete', $_]) for reverse(0 .. $current - 1);

	_add($client, [ @$urls[$keep + 1 .. $#$urls] ]);

	# tracks before the playing one: append each, then move it into place
	my $length = @$urls - $keep;
	for my $index (0 .. $keep - 1) {
		_add($client, [ $urls->[$index] ]);
		$client->execute(['playlist', 'move', $length + $index, $index]);
	}
}

# The queue as it plays (in shuffle order if shuffle is on), and the tracks
# autoplay picked to follow it.
sub _playOrder {
	my ($state) = @_;

	my $tracks   = $state->{tracks} || [];
	my $shuffled = $state->{shuffled_track_indexes} || [];

	my $queue = $state->{shuffle_mode} && @$shuffled == @$tracks
		? [ grep { $_ } map { $tracks->[$_] } @$shuffled ]
		: $tracks;

	return ($queue, $state->{autoplay_tracks} || []);
}

# The same item of the same queue: item ids alone repeat across queues.
sub _same {
	my ($a, $b) = @_;
	return ($a->{queue_item_id} // 0) == ($b->{queue_item_id} // 0) && $a->{track_id} == $b->{track_id};
}

sub _indexOf {
	my ($tracks, $track) = @_;
	for my $index (0 .. $#$tracks) {
		return $index if _same($tracks->[$index], $track);
	}
	return;
}

sub _key {
	my ($tracks) = @_;
	return join ',', map { ($_->{queue_item_id} // 0) . ':' . $_->{track_id} } @$tracks;
}

1;
