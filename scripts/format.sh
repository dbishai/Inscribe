#!/bin/sh
# Rewrites every Swift file to match .swift-format. The build only reports problems
# (build plugins can't change sources); this fixes them.
set -eu
cd "$(dirname "$0")/.."
exec xcrun swift-format format --in-place --parallel --recursive \
    --configuration .swift-format Package.swift App ActivityExtension Sources Tests UITests Plugins
