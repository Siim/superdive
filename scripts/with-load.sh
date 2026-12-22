#!/bin/zsh
# Runs a command while the Mac is heavily loaded, always in the same way, to compare with a quiet Mac.
#   scripts/with-load.sh [--workers N] COMMAND [ARGS...]
# The load: two busy workers per core (N workers with --workers), each keeping one core busy and going through 64 MB of
# memory over and over. It starts 3 seconds before the command and ends with it, however it ends: a worker whose script is
# gone stops by itself. Its exit code is the command's. The load average goes to stderr before and after.
set -u
workers=$(( $(sysctl -n hw.logicalcpu) * 2 ))
if [[ ${1:-} == --workers ]]; then workers=${2:-}; shift 2 || true; fi
if (( $# == 0 )) || [[ $workers != <1-256> ]]; then
    print -u2 "usage: scripts/with-load.sh [--workers N] COMMAND [ARGS...]"; exit 2
fi
work='my $parent = shift; my $memory = "x" x (64 << 20); my $sum = 0;
while (getppid() == $parent) { for (my $i = 0; $i < length($memory); $i += 4096) { $sum += ord(substr($memory, $i, 1)); substr($memory, $i, 1) = chr($i % 256) } }'
typeset -a pids
stop() { (( $#pids )) && kill $pids 2>/dev/null; pids=() }
trap stop EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
for (( n = 0; n < workers; n++ )); do /usr/bin/perl -e $work $$ & pids+=($!); done
sleep 3
print -u2 "with-load: $workers workers on $(sysctl -n hw.logicalcpu) cores, load average $(sysctl -n vm.loadavg)"
"$@"; code=$?
print -u2 "with-load: load average $(sysctl -n vm.loadavg)"
exit $code
