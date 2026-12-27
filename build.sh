#!/bin/zsh
# Builds the three helpers next to this script. Needs Xcode's command line tools (xcode-select --install).
set -e
cd "${0:A:h}"
# Runs on macOS 14 and later, Apple silicon and Intel: built for each, then joined into one file.
MIN=14.0
for n in vd ears chatvoice; do
  swiftc -O -target arm64-apple-macos$MIN $n.swift -o $n.arm64
  swiftc -O -target x86_64-apple-macos$MIN $n.swift -o $n.x86_64
  lipo -create $n.arm64 $n.x86_64 -output $n.new && rm -f $n.arm64 $n.x86_64
  mv -f $n.new $n                                          # never overwrite a helper in place while it runs
done
echo "built: vd, ears, chatvoice"
