#!/bin/sh
# CI only: start an unlocked password store (GNOME Keyring, empty password) in
# this D-Bus session, the way a logged-in desktop has one, then run the command.
# Without it the app's first credential lookup waits forever on an unlock prompt
# that nobody can answer.
set -e
printf '' | gnome-keyring-daemon --unlock --replace --daemonize --components=secrets >/dev/null
exec "$@"
