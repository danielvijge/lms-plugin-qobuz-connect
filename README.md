# Qobuz Connect for Lyrion Music Server

Makes LMS players Qobuz Connect devices: the Qobuz apps on phones, tablets
and desktops list them next to their other devices, and play on them.

- Needs the official Qobuz plugin, signed in. Each player uses the Qobuz
  account the Qobuz plugin assigns to it (Qobuz menu > Select account) and
  shows up only in that account's apps; switching the account moves it.
- Choose the players under Settings > Advanced > Qobuz Connect.
- When an app picks a player, the Connect queue is copied into the
  player's playlist, so LMS controllers, remotes and buttons keep working.
  Tracks Qobuz's autoplay lines up are added as playback reaches them.

The Qobuz plugin does the streaming. This plugin only speaks the Qobuz
Connect protocol: protobuf messages over a WebSocket to the Qobuz cloud,
written after the [qobuz-connect](https://github.com/ciaens/qobuz-connect)
crate (MIT). It relies on internals of the Qobuz plugin and checks for
them at startup.
