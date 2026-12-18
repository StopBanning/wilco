#!/bin/zsh
# listen.sh [--model sonnet|haiku|opus] "App" ["Another app" ...]: the voice drive with nothing to press (Sonnet by default). Talk; when you pause it is sent.
# Enter in this window stops or starts listening; say "hang up" or press Ctrl-C to end. Nothing is spoken back:
# the pill at the top of the screen shows what was heard, what it is doing and the answer.
# The microphone is the Mac's default input (System Settings > Sound > Input). Speech is turned into text on this Mac
# by Larynx's own engine; the sound is never kept.
VD_LISTEN=1 exec "${0:A:h}/talk.sh" "$@"
