#!/bin/zsh
# Builds the two helpers next to this script. Needs Xcode's command line tools (xcode-select --install).
set -e
cd "${0:A:h}"
swiftc -O vd.swift -o vd.new && mv -f vd.new vd          # never overwrite a helper in place while it runs
swiftc -O ears.swift -o ears.new && mv -f ears.new ears
echo "built: vd, ears"
