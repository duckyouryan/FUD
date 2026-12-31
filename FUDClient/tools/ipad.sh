#!/usr/bin/env zsh
# Run a command on the jailbroken iPad 2 (iOS 6.1). Reachable either over
# Wi-Fi (default) or through the usbmuxd proxy: FUD_IPAD_IP=localhost
# FUD_IPAD_PORT=2222. Legacy ssh-rsa host key handling lives in ~/.ssh/config.
host=${FUD_IPAD_IP:-ipad-2.local}
port=${FUD_IPAD_PORT:-22}
exec ssh -p "$port" "root@$host" "$@"
