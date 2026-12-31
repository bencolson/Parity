#!/bin/sh
# Xcode Cloud: the Xcode project is generated from project.yml (it isn't committed), so make it here,
# then resolve Swift packages so the build can run with automatic resolution turned off.
set -eu

cd "$CI_PRIMARY_REPOSITORY_PATH"
brew install xcodegen
xcodegen generate

# Xcode Cloud turns automatic package resolution off for the whole machine, which would also stop the
# resolve below. Allow it for this step only; the build itself then uses the Package.resolved it writes.
defaults write com.apple.dt.Xcode IDEPackageOnlyUseVersionsFromResolvedFile -bool NO
defaults write com.apple.dt.Xcode IDEDisableAutomaticPackageResolution -bool NO
xcodebuild -resolvePackageDependencies -project Parity.xcodeproj -scheme "${CI_XCODE_SCHEME:-ParityiOS}"
defaults write com.apple.dt.Xcode IDEPackageOnlyUseVersionsFromResolvedFile -bool YES
defaults write com.apple.dt.Xcode IDEDisableAutomaticPackageResolution -bool YES
test -f Parity.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
