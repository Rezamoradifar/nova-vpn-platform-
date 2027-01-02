#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")"
[[ $(uname -sm) == 'Linux x86_64' ]]
gcc -std=c11 -O2 -Wall -Wextra -Werror -fstack-protector-strong -D_FORTIFY_SOURCE=2 -static -s relay.c -o zen-relay
digest=$(sha256sum zen-relay | cut -d' ' -f1)
{
    sed "s/@@DIGEST@@/$digest/" install.in
    echo ": <<'__ZEN_END__'"
    echo '__ZEN_SOURCE__'
    cat relay.c
    echo '__ZEN_BINARY__'
    gzip -9nc zen-relay | base64
    echo '__ZEN_END__'
} > ZenRelay.sh
chmod 700 ZenRelay.sh
bash -n ZenRelay.sh
bash ZenRelay.sh --verify
bash ZenRelay.sh --source | cmp - relay.c
