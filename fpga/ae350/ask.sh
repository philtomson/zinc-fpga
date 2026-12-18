#!/bin/sh
# ask.sh [PORT [QUESTION]]: ask the AE350 whether it is alive (AE350?), or to ping
# the machine over the link (LINK?). Nothing else may be using the port, unless it is only listening.
port=${1:-/dev/ttyUSB1}
q=${2:-AE350?}
stty -F "$port" 115200 raw -echo -crtscts
timeout ${WAIT:-3} cat "$port" &
sleep 0.5
printf '%s' "$q" > "$port"
wait
