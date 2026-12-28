#!/bin/zsh
# Tests the Intelligram account models (app/Shared/Core/AIProxyAccount.swift: decoding the contract's
# sample answers, what a 401/404/400 means, when the device is sent) on their own, without the app.
set -euo pipefail
cd "${0:A:h}/.."
OUT=build/tests; mkdir -p $OUT
xcrun swiftc -swift-version 6 -strict-concurrency=complete -o $OUT/aiproxy-account \
  app/Shared/Core/AIProxyAccount.swift app/Tests/AIProxyAccount/main.swift
$OUT/aiproxy-account
