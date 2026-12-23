#!/bin/zsh
# Compiles the test program. Usage: Tests/build.sh SCRATCH_DIR
cd "${0:A:h}/.."; T=$1; SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk(N) | tail -1)
swiftc -swift-version 5 -sdk ${SDK:-$(xcrun --show-sdk-path)} -target arm64-apple-macosx14.0 -F Vendor -framework VLCKit \
  $(ls Sources/*.swift | grep -v App.swift) Tests/tests.swift -o $T/T.app/Contents/MacOS/tests 2>&1 | grep error:; exit $pipestatus[1]
