package Plugins::QobuzConnect::Settings;

use strict;
use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

my $prefs = preferences('plugin.qobuzconnect');

sub name {
	return Slim::Web::HTTP::CSRF->protectName('PLUGIN_QOBUZ_CONNECT');
}

sub page {
	return Slim::Web::HTTP::CSRF->protectURI('plugins/QobuzConnect/settings/basic.html');
}

# One switch per player: whether it shows up in the Qobuz apps.
sub handler {
	my ($class, $client, $params) = @_;

	my @players = sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients();

	if ($params->{saveSettings}) {
		for my $player (@players) {
			$prefs->client($player)->set('enabled', $params->{ 'enabled_' . $player->id } ? 1 : 0);
		}
	}

	my $usable = Plugins::QobuzConnect::Plugin::qobuzIsUsable();

	$params->{qobuzUsable} = $usable;
	$params->{players} = [ map { {
		id      => $_->id,
		name    => $_->name,
		enabled  => Plugins::QobuzConnect::Plugin::isEnabled($_) ? 1 : 0,
		accounts => [ map { {
			name      => $_->[0],
			statusKey => 'PLUGIN_QOBUZ_CONNECT_STATUS_' . uc($_->[1]),
		} } @{ Plugins::QobuzConnect::Plugin::status($_) } ],
	} } @players ];

	return $class->SUPER::handler($client, $params);
}

1;
