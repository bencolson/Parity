#!/bin/sh
# Xcode Cloud: the Xcode project is generated from project.yml (it isn't committed), so make it here,
# then resolve Swift packages so the build can run with automatic resolution turned off.
set -eu

cd "$CI_PRIMARY_REPOSITORY_PATH"
brew install xcodegen
xcodegen generate
xcodebuild -resolvePackageDependencies -project Parity.xcodeproj -scheme "${CI_XCODE_SCHEME:-ParityiOS}"
