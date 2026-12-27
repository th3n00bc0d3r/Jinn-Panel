#!/bin/sh
# JinnPanel: starts a Node.js app (cPanel > Node.js Apps). ExecStart of its
# unit jinnpanel-node-<account>-<id> (hostpanel-worker nodeAppsSync), so it
# runs as the account: the log is opened by the account, never by root.
#   $1 node binary   $2 startup file (relative to the app folder = cwd)   $3 log file
node="$1"; app="$2"; log="$3"
umask 027
size=$(stat -c %s "$log" 2>/dev/null || echo 0)
if [ "$size" -gt 10485760 ]; then
    mv -f "$log" "$log.1"
fi
printf '[%s] [jinnpanel] starting %s with Node.js %s on port %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$app" "$("$node" --version)" "$PORT" >> "$log"
if [ ! -f "$app" ]; then
    printf '[jinnpanel] %s/%s does not exist - upload your app or change the startup file.\n' "$PWD" "$app" >> "$log"
    exit 1
fi
exec "$node" "$app" >> "$log" 2>&1
