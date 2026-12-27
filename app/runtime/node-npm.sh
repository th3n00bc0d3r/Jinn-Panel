#!/bin/sh
# JinnPanel: npm for a Node.js app, in its folder (cwd), as the account
# (hostpanel-worker nodeNpm, a transient unit): npm install, or
# npm run <script>. The log's last line says how it ended; the panel reads
# it (NodeAppService::npmState).
#   $1 npm binary   $2 log file   [$3 "run"  $4 script name]
npm="$1"; log="$2"; mode="${3:-install}"; script="$4"
umask 027
{
    if [ "$mode" = run ]; then
        printf '[%s] [jinnpanel] npm run %s in %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$script" "$PWD"
    else
        printf '[%s] [jinnpanel] npm install in %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$PWD"
    fi
    if [ ! -f package.json ]; then
        printf 'There is no package.json in %s - nothing to do.\n' "$PWD"
        code=1
    elif [ "$mode" = run ]; then
        "$npm" --no-update-notifier run "$script" 2>&1
        code=$?
    else
        "$npm" install --no-audit --no-fund --no-update-notifier 2>&1
        code=$?
    fi
    printf '[jinnpanel] npm finished with exit code %s\n' "$code"
} > "$log" 2>&1
