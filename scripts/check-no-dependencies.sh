#!/usr/bin/env bash
# Fails if the project depends on anything other than Apple frameworks.
# Capture's privacy promise: no third-party code touches your content.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
err() { echo "ERROR: $*" >&2; fail=1; }

# 1. No external Swift packages in Package.swift (the local CaptureKit target is fine).
if grep -nE '^[^/]*\.package\(' Package.swift; then
  err "Package.swift declares a package dependency."
fi

# 2. No remote packages in the XcodeGen spec (only the local `path:` package is allowed).
if grep -nE '^\s*(url|github|git|from|exactVersion|minorVersion|majorVersion|branch|revision):' project.yml; then
  err "project.yml references a remote package."
fi

# 3. No other dependency managers or lockfiles.
for f in Package.resolved Podfile Podfile.lock Cartfile Cartfile.resolved; do
  if [ -e "$f" ]; then err "Found $f."; fi
done
if find . -name Package.resolved -not -path './.build/*' -not -path './.git/*' | grep -q .; then
  err "Found a Package.resolved file."
fi
if find . \( -name '*.xcframework' -o -name '*.framework' -o -name '*.podspec' \) \
     -not -path './.build/*' -not -path './.git/*' | grep -q .; then
  err "Found a bundled binary framework or podspec."
fi

# 4. Every import must be an Apple framework, the Swift runtime, or CaptureKit itself.
allowed='Foundation|SwiftUI|Observation|UIKit|AVFoundation|CoreData|Security|Network|BackgroundTasks|AppIntents|os|UniformTypeIdentifiers|Testing|CaptureKit|Darwin|Dispatch|Combine|CryptoKit|OSLog|Synchronization'
bad=$(grep -rhE '^[[:space:]]*(@preconcurrency[[:space:]]+)?import[[:space:]]+[A-Za-z_]' \
        Sources App Tests --include='*.swift' \
      | sed -E 's/^[[:space:]]*(@preconcurrency[[:space:]]+)?import[[:space:]]+([A-Za-z_0-9]+).*/\2/' \
      | sort -u | grep -vxE "$allowed" || true)
if [ -n "$bad" ]; then
  err "Unapproved imports: $(echo $bad | tr '\n' ' '). Add to the allowlist only if it is an Apple framework."
fi

if [ "$fail" -ne 0 ]; then
  echo "Dependency check FAILED. Capture uses Apple frameworks only (see README)." >&2
  exit 1
fi
echo "OK: no third-party dependencies."
