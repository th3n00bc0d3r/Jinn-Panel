#!/bin/sh
# JinnPanel: npm install for a Node.js app, in its folder (cwd), as the
# account (hostpanel-worker nodeNpm, a transient unit). The log's last line
# says how it ended; the panel reads it (NodeAppService::npmState).
#   $1 npm binary   $2 log file
npm="$1"; log="$2"
umask 027
{
    printf '[%s] [jinnpanel] npm install in %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$PWD"
    if [ -f package.json ]; then
        "$npm" install --no-audit --no-fund --no-update-notifier 2>&1
        code=$?
    else
        printf 'There is no package.json in %s - nothing to install.\n' "$PWD"
        code=1
    fi
    printf '[jinnpanel] npm finished with exit code %s\n' "$code"
} > "$log" 2>&1
