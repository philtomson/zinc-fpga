#!/bin/sh
# ask.sh [PORT]: ask the AE350 whether it is alive. Nothing else may be using the port.
port=${1:-/dev/ttyUSB1}
stty -F "$port" 115200 raw -echo -crtscts
timeout 3 cat "$port" &
sleep 0.5
printf 'AE350?' > "$port"
wait
