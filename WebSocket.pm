package Plugins::QobuzConnect::WebSocket;

# A non-blocking WebSocket client on LMS's own event loop: TLS through
# Slim::Networking::Async, framing through Protocol::WebSocket. Messages are
# binary both ways. Protocol::WebSocket::Client isn't used because it decodes
# every message as UTF-8 text.
#
#   my $ws = Plugins::QobuzConnect::WebSocket->new(
#       url       => 'wss://...',
#       onOpen    => sub { },
#       onMessage => sub { my $bytes = shift },
#       onClose   => sub { my $reason = shift },
#   );
#   $ws->send($bytes);
#   $ws->close;

use strict;

use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Protocol::WebSocket::Frame;
use Protocol::WebSocket::Handshake::Client;
use Scalar::Util qw(weaken);
use Time::HiRes;

use Slim::Networking::Select;
use Slim::Utils::Log;
use Slim::Utils::Timers;

my $log = logger('plugin.qobuzconnect');

use constant CONNECT_TIMEOUT => 15;
use constant KEEPALIVE       => 30;
use constant SILENCE         => 2 * KEEPALIVE;
use constant MAX_MESSAGE     => 4 * 1024 * 1024;

sub new {
	my ($class, %args) = @_;

	my $self = bless { %args, open => 0 }, $class;

	$self->_connect;
	return $self;
}

sub send {
	my ($self, $bytes) = @_;

	return unless $self->{open};

	my $frame = Protocol::WebSocket::Frame->new(type => 'binary', masked => 1, buffer => $bytes);
	$self->_write($frame->to_bytes);
}

sub close {
	my ($self) = @_;
	delete $self->{onClose};
	$self->_shutdown;
}

sub isOpen { $_[0]->{open} }

sub _connect {
	my ($self) = @_;

	my ($scheme, $host, $port) = $self->{url} =~ m{^(wss?)://([^/:]+)(?::(\d+))?};
	return $self->_shutdown("bad url $self->{url}") unless $host;

	$self->{handshake} = Protocol::WebSocket::Handshake::Client->new(url => $self->{url});
	$self->{frames} = Protocol::WebSocket::Frame->new(max_payload_size => MAX_MESSAGE);

	my $weak = $self;
	weaken($weak);

	my $async = $self->{async} = Plugins::QobuzConnect::WebSocket::Async->new;
	$async->tls($scheme eq 'wss');
	$async->open({
		Host      => $host,
		PeerPort  => $port || ($scheme eq 'wss' ? 443 : 80),
		Timeout   => CONNECT_TIMEOUT,
		onConnect => sub { $weak && $weak->_connected },
		onError   => sub { $weak && $weak->_shutdown("connect failed: $_[1]") },
	});
}

sub _connected {
	my ($self) = @_;

	my $socket = $self->{socket} = $self->{async}->socket;

	my $weak = $self;
	weaken($weak);

	Slim::Networking::Select::addRead($socket, sub { $weak && $weak->_read });
	$self->_write($self->{handshake}->to_string);

	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + CONNECT_TIMEOUT, \&_handshakeTimeout);
}

sub _handshakeTimeout {
	my ($self) = @_;
	$self->_shutdown('no handshake') unless $self->{open};
}

sub _read {
	my ($self) = @_;

	my $socket = $self->{socket} or return;

	# TLS may hold more than select() can see: read until the socket is dry.
	while (1) {
		my $n = sysread($socket, my $buffer, 16384);

		if (!defined $n) {
			return if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
			return $self->_shutdown("read failed: $!");
		}
		return $self->_shutdown('closed by the server') if $n == 0;

		$self->{seen} = Time::HiRes::time();
		$self->_received($buffer);
		return unless $self->{socket};
	}
}

sub _received {
	my ($self, $buffer) = @_;

	my $handshake = $self->{handshake};
	if (!$handshake->is_done) {
		return $self->_shutdown('handshake failed: ' . ($handshake->error || '?')) unless $handshake->parse($buffer);
		return unless $handshake->is_done;

		$self->{open} = 1;
		$self->_keepalive;
		$self->{onOpen}->() if $self->{onOpen};
		return unless $self->{socket};
	}

	my $frames = $self->{frames};
	$frames->append($buffer);

	while (1) {
		my $bytes = eval { $frames->next_bytes };
		return $self->_shutdown("bad frame: $@") if $@;
		last unless defined $bytes;

		if ($frames->is_close) {
			return $self->_shutdown('closed by the server');
		}
		elsif ($frames->is_ping) {
			$self->_write(Protocol::WebSocket::Frame->new(type => 'pong', masked => 1, buffer => $bytes)->to_bytes);
		}
		elsif (!$frames->is_pong) {
			$self->{onMessage}->($bytes);
			return unless $self->{socket};
		}
	}
}

# Pings every half minute; a server silent for a minute is gone.
sub _keepalive {
	my ($self) = @_;
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + KEEPALIVE, \&_keepaliveTick);
}

sub _keepaliveTick {
	my ($self) = @_;

	return unless $self->{open};

	if (Time::HiRes::time() - ($self->{seen} || 0) > SILENCE) {
		return $self->_shutdown('the server went silent');
	}

	$self->_write(Protocol::WebSocket::Frame->new(type => 'ping', masked => 1)->to_bytes);
	$self->_keepalive;
}

sub _write {
	my ($self, $bytes) = @_;
	Slim::Networking::Select::writeNoBlock($self->{socket}, \$bytes) if $self->{socket};
}

sub _shutdown {
	my ($self, $reason) = @_;

	Slim::Utils::Timers::killTimers($self, \&_handshakeTimeout);
	Slim::Utils::Timers::killTimers($self, \&_keepaliveTick);

	if (my $socket = delete $self->{socket}) {
		Slim::Networking::Select::removeRead($socket);
		Slim::Networking::Select::removeWrite($socket);
		Slim::Networking::Select::removeWriteNoBlockQ($socket);
	}
	if (my $async = delete $self->{async}) {
		$async->disconnect;
	}

	$self->{open} = 0;

	if (my $onClose = delete $self->{onClose}) {
		$onClose->($reason || 'closed');
	}
}

sub DESTROY {
	my $self = shift;
	$self->close;
}


package Plugins::QobuzConnect::WebSocket::Async;

# Slim::Networking::Async opens plain sockets; this opens TLS ones for wss.

use strict;
use base qw(Slim::Networking::Async);

use Slim::Networking::Async::Socket::HTTPS;

__PACKAGE__->mk_accessor(rw => 'tls');

sub new_socket {
	my ($self, %args) = @_;

	return $self->SUPER::new_socket(%args) unless $self->tls;

	return Slim::Networking::Async::Socket::HTTPS->new(
		%args,
		SSL_hostname => $args{Host},
	);
}

1;
