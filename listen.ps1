# listen.ps1 [--model sonnet|haiku|opus] "App" ["Another app" ...]: listen.sh for Windows, the voice drive with nothing
# to press. Talk; when you pause it is sent. Enter in this window stops or starts listening; say "hang up" or press
# Ctrl-C to end. The microphone is Windows' default input (Settings > System > Sound > Input). Speech is turned into
# text on this PC; the sound is never kept.
$env:VD_LISTEN = '1'
& (Join-Path $PSScriptRoot 'talk.ps1') @args
exit $LASTEXITCODE
