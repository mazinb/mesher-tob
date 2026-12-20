#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the actual pure model declarations without UIKit or a signing identity.
{
  echo 'import Foundation'
  sed -n '/^struct ToolActivity:/,/^}/p' ios/Hermes/Models/ToolActivity.swift
  sed -n '/^struct AuthTokens:/,/^}/p' ios/Hermes/Networking/NativeSignIn.swift
} > "$tmp/Types.swift"
{
  echo 'import Foundation'
  echo 'import CryptoKit'
  sed -n '/^func digest(/,/^}/p' ios/Hermes/App/Alerts.swift
  sed -n '/^struct PulseItem:/,/^@MainActor/{ /^@MainActor/!p; }' ios/Hermes/App/Pulse.swift
  # FM curator pure logic (P2): pool contract, invariants, tier ladder, telemetry schema.
  for sym in CuratorCandidate CandidatePool CuratorPick CuratedOrder CuratorPolicy CuratorPCCFallback CuratorInvariants CuratorRecovery CuratorTier CuratorTelemetryEvent CuratorTelemetry CuratorBackgroundOrder; do
    sed -E -n "/^(struct|enum) $sym[ :]/,/^}/p" ios/Hermes/Intelligence/CuratorService.swift
  done
  # background-inference pure helpers (fingerprint fn + order struct).
  sed -E -n '/^func curatorPoolFingerprint/,/^}/p' ios/Hermes/Intelligence/CuratorService.swift
  # snake_case Decodable inits live in extensions; the smoke must decode the real contract.
  sed -E -n '/^extension (CuratorCandidate|CandidatePool)/,/^}/p' ios/Hermes/Intelligence/CuratorService.swift
} >> "$tmp/Types.swift"
cp tests/mobile.swift "$tmp/main.swift"
swiftc "$tmp/main.swift" "$tmp/Types.swift" ios/Hermes/Models/{JSONValue,Artifacts,Plans}.swift ios/Hermes/App/ServerSettings.swift -o "$tmp/check"
"$tmp/check"
