#!/bin/zsh
# Quits a running Closy and waits until it is gone: `open` right after pkill fails with
# LaunchServices error -600 while the old instance is still shutting down (force after 5 s).
if pgrep -x Closy >/dev/null; then
  pkill -x Closy || true
  for _ in {1..25}; do pgrep -x Closy >/dev/null || break; sleep 0.2; done
  pkill -9 -x Closy 2>/dev/null || true
  sleep 0.3
fi
exit 0
