package Plugins::QobuzConnect::Plugin;

# Makes LMS players Qobuz Connect devices: the Qobuz apps on phones and
# desktops can pick them and play on them. Each player uses the Qobuz account
# the Qobuz plugin assigns to it, and the Qobuz plugin does the streaming.

use strict;
use base qw(Slim::Plugin::Base);

use Scalar::Util qw(blessed);

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::QobuzConnect::Renderer;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.qobuzconnect',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_QOBUZ_CONNECT',
});

my $prefs = preferences('plugin.qobuzconnect');

# client id => Plugins::QobuzConnect::Renderer
my %renderers;

my $version;

sub initPlugin {
	my $class = shift;

	$class->SUPER::initPlugin(@_);

	$version = $class->_pluginDataFor('version');

	if (main::WEBUI) {
		require Plugins::QobuzConnect::Settings;
		Plugins::QobuzConnect::Settings->new;
	}
}

# Runs after every plugin's initPlugin, so the Qobuz plugin is loaded by now.
sub postinitPlugin {
	if (!qobuzIsUsable()) {
		$log->warn('The Qobuz plugin is missing or incompatible, Qobuz Connect stays off.');
		return;
	}

	Slim::Control::Request::subscribe(\&_clientEvent, [['client'], ['new', 'reconnect', 'disconnect', 'forget']]);

	$prefs->setChange(sub { sync($_[2]) }, 'enabled');

	# a player switched to another account
	my $qobuzPrefs = preferences('plugin.qobuz');
	$qobuzPrefs->setChange(sub { restart($_[2]) }, 'userId');

	# Accounts change when someone signs in again: players that had no
	# working account get another try. The others keep their connection.
	$qobuzPrefs->setChange(sub {
		for my $client (Slim::Player::Client::clients()) {
			restart($client) if status($client) =~ /^(?:rejected|noaccount)$/;
		}
	}, 'accounts');

	sync($_) for Slim::Player::Client::clients();
}

sub shutdownPlugin {
	$_->stop for values %renderers;
	%renderers = ();
}

# Starts or stops the player's Qobuz Connect device to match its setting.
sub sync {
	my ($client) = @_;

	return unless blessed $client && $client->can('id');

	my $id = $client->id;
	my $wanted = $prefs->client($client)->get('enabled') && $client->connected && qobuzIsUsable();

	if ($wanted && !$renderers{$id}) {
		main::INFOLOG && $log->is_info && $log->info($client->name . ': joining Qobuz Connect');
		$renderers{$id} = Plugins::QobuzConnect::Renderer->new($client, $version);
	}
	elsif (!$wanted && $renderers{$id}) {
		main::INFOLOG && $log->is_info && $log->info($client->name . ': leaving Qobuz Connect');
		delete($renderers{$id})->stop;
	}
}

sub restart {
	my ($client) = @_;

	return unless blessed $client && $client->can('id');

	if (my $renderer = delete $renderers{ $client->id }) {
		$renderer->stop;
	}
	sync($client);
}

# off, connecting, ready, active, rejected or noaccount
sub status {
	my ($client) = @_;
	my $renderer = $renderers{ $client->id };
	return $renderer ? $renderer->status : 'off';
}

# The Qobuz plugin's app id, and the token of the account it assigns to the
# player; with no account assigned, the plugin would use its first one.
sub credentials {
	my ($client) = @_;

	my $userId = preferences('plugin.qobuz')->client($client)->get('userId')
		|| Plugins::Qobuz::API::Common->getSomeUserId();

	return (Plugins::Qobuz::API->aid, $userId && Plugins::Qobuz::API::Common->getToken($userId));
}

sub accountName {
	my ($client) = @_;

	my $userId = preferences('plugin.qobuz')->client($client)->get('userId')
		|| Plugins::Qobuz::API::Common->getSomeUserId()
		|| return '';

	my $account = Plugins::Qobuz::API::Common->getAccountData($userId) || {};
	my $user = $account->{userdata} || {};
	return $user->{display_name} || $user->{login} || '';
}

# The Qobuz plugin's internals this relies on.
sub qobuzIsUsable {
	return Slim::Utils::PluginManager->isEnabled('Plugins::Qobuz::Plugin')
		&& Plugins::Qobuz::API->can('aid')
		&& Plugins::Qobuz::API::Common->can('getToken')
		&& Plugins::Qobuz::API::Common->can('getSomeUserId')
		&& Plugins::Qobuz::API::Common->can('getAccountData')
		&& Plugins::Qobuz::API::Common->can('getUrl')
		&& Plugins::Qobuz::API::Common->can('_precacheTracks') ? 1 : 0;
}

sub _clientEvent {
	my ($request) = @_;

	my $client = $request->client or return;

	if ($request->isCommand([['client'], ['disconnect', 'forget']])) {
		if (my $renderer = delete $renderers{ $client->id }) {
			$renderer->stop;
		}
		return;
	}

	sync($client);
}

1;
