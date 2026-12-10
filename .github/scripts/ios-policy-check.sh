#!/usr/bin/env bash
# Release-blocking checks on the iOS app (AGENTS.md rules 2-3, D-018, D-111).
#
#   ios-policy-check.sh <path to a Release Pairline.app>
#
# - one third-party dependency only: RevenueCat's purchases SDK, at the exact version project.yml pins (D-111);
#   no package managers, no other package
# - RevenueCat set up as D-111 says (no device identifier, no ad events, no diagnostics) and none of its attribution,
#   identity or customer-attribute calls used
# - no analytics, ads, crash-reporting, attribution or IP-lookup SDKs in the sources or the binary
# - the debug-only TCP transport, pairing-link handling and launch options are not in the Release binary
# - no App Transport Security exceptions
# - privacy manifests: the app's own code collects nothing; RevenueCat's declares purchase history only (D-097, D-111)
set -euo pipefail
export LC_ALL=C

app="${1:?usage: ios-policy-check.sh <Pairline.app>}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
fail=0
# The checks below feed text to grep through here-strings, which bash writes to a temporary file when they're long
# (the binary's strings are megabytes). On a full disk that fails, grep reads nothing and every check would pass: stop
# instead. The probe is long enough to take the same path.
if ! grep -q probe <<<"$(printf '%0200000d' 0)probe" 2>/dev/null; then
  echo "::error::Can't write temporary files (disk full?): the checks can't run."
  exit 1
fi

# The one package allowed (D-111). Upgrading it means a new DECISIONS.md entry and a fresh read of what it sends.
rc_package="RevenueCat"
rc_url="https://github.com/RevenueCat/purchases-ios-spm"
rc_identity="purchases-ios-spm"
rc_bundle="RevenueCat_RevenueCat.bundle"

echo "== Sources"
for file in Podfile Cartfile Package.swift; do
  if find "$root/ios" -name "$file" -not -path '*/build/*' -not -path '*/DerivedData/*' | grep -q .; then
    echo "::error::Found $file: third-party dependencies need a DECISIONS.md entry (AGENTS.md)."
    fail=1
  fi
done
if grep -qs "XCRemoteSwiftPackageReference" "$root/ios/project.yml"; then
  echo "::error::project.yml declares an Xcode package reference."
  fail=1
fi

# project.yml's `packages:` block: RevenueCat from its own repository, at one exact version, and nothing else.
block="$(awk '/^packages:/{on=1; next} on && /^[^[:space:]#]/{on=0} on' "$root/ios/project.yml")"
names="$(grep -E '^  [A-Za-z0-9_.-]+:' <<<"$block" | sed -E 's/^  ([^:]+):.*/\1/' || true)"
rc_version="$(sed -nE 's/^[[:space:]]+exactVersion:[[:space:]]*"?([0-9][0-9.]*)"?[[:space:]]*$/\1/p' <<<"$block")"
if [[ -n "$names" && "$names" != "$rc_package" ]]; then
  echo "::error::project.yml declares Swift packages other than $rc_package (D-111): $(tr '\n' ' ' <<<"$names")"
  fail=1
elif [[ -n "$names" ]]; then
  if ! grep -qE "^[[:space:]]+url:[[:space:]]*$rc_url[[:space:]]*$" <<<"$block" || [[ -z "$rc_version" ]] ||
     grep -qE '^[[:space:]]+(from|majorVersion|minorVersion|branch|revision|minVersion|maxVersion):' <<<"$block"; then
    echo "::error::$rc_package must come from $rc_url at an exactVersion (D-111)."
    fail=1
  else
    echo "Swift packages: $rc_package $rc_version only."
  fi
fi

# Package.resolved, which Xcode writes when it fetches the package: pins RevenueCat at that version, nothing else.
while IFS= read -r resolved; do
  [[ -n "$resolved" ]] || continue
  identities="$(sed -nE 's/^[[:space:]]*"identity"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$resolved" | sort -u)"
  versions="$(sed -nE 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$resolved" | sort -u)"
  if [[ -z "$names" || "$identities" != "$rc_identity" || "$versions" != "$rc_version" ]]; then
    echo "::error::$resolved pins something other than $rc_identity $rc_version (D-111)."
    fail=1
  fi
done < <(find "$root/ios" -name Package.resolved -not -path '*/build/*' -not -path '*/DerivedData/*')

forbidden='Firebase|Crashlytics|Sentry|AppsFlyer|Adjust(Sdk)?\b|Branch\.io|Mixpanel|Amplitude|Segment|Bugsnag|Instabug|Datadog|NewRelic|AppCenter|FBSDK|FacebookCore|OneSignal|Flurry|YandexMobileMetrica|ipinfo|ipwho|Kochava|Singular|Embrace|PostHog|GoogleMobileAds|GoogleAnalytics'
if hits="$(grep -rEn "import ($forbidden)" "$root/ios" --include='*.swift' || true)" && [[ -n "$hits" ]]; then
  echo "::error::Forbidden SDK imports:"
  echo "$hits"
  fail=1
else
  echo "No forbidden SDK imports."
fi

# RevenueCat may only buy, restore and read purchases (D-111): no paywall UI module, and none of the SDK's calls that
# send identifiers, attribution data or customer attributes.
rc_calls='\.(collectDeviceIdentifiers|enableAdServicesAttributionTokenCollection|setAttributes|setEmail|setPhoneNumber|setDisplayName|setPushToken|setMediaSource|setCampaign|setAdGroup|setKeyword|setCreative|logIn|logOut)\(|\.attribution\b|import RevenueCatUI'
if hits="$(grep -rEn "$rc_calls" "$root/ios" --include='*.swift' || true)" && [[ -n "$hits" ]]; then
  echo "::error::RevenueCat calls that send more than purchases (D-111):"
  echo "$hits"
  fail=1
fi
rc_store="$root/ios/Pairline/Store/RevenueCatStore.swift"
if [[ -n "$names" ]]; then
  for setting in 'deviceIdentifierCollectionMode: .manualOnly' 'adTrackingEnabled: false' 'diagnosticsEnabled: false'; do
    if ! grep -qF ".with($setting)" "$rc_store" 2>/dev/null; then
      echo "::error::RevenueCatStore must configure RevenueCat with .with($setting) (D-111, docs/PRIVACY.md)."
      fail=1
    fi
  done
  if [[ "$(grep -rlE 'Purchases\.configure\(' "$root/ios" --include='*.swift' | wc -l | tr -d ' ')" != "1" ]]; then
    echo "::error::RevenueCat must be configured in one place only, RevenueCatStore (D-111)."
    fail=1
  fi
fi

echo "== Binary: $app"
binary="$app/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Info.plist")"
symbols="$(strings -a "$binary"; nm -U "$binary" 2>/dev/null || true)"
for marker in TCPConnector TCPTransport PairlinePairLink PairlineAccess PairlineRemoteAccess PairlineTCPPort PairlineMarketing PairlineDemoCloud PairlineSendSMS PairlineDial PairlineRemoteSpike remote-spike-token; do
  if grep -q "$marker" <<<"$symbols"; then
    echo "::error::The Release binary contains debug-only code: $marker (keep it behind #if DEBUG, D-018)."
    fail=1
  fi
done
# The debug TCP link's 127.0.0.1. RevenueCat's DNSChecker holds that address once in each architecture (it tells an ad
# blocker that points api.revenuecat.com at this device from a network error), so more than that is ours.
loopback="$(grep -c '127\.0\.0\.1' <<<"$(strings -a "$binary")" || true)"
allowed=0
[[ -d "$app/$rc_bundle" ]] && allowed="$(lipo -archs "$binary" 2>/dev/null | wc -w | tr -d ' ')"
if (( loopback > allowed )); then
  echo "::error::The Release binary contains debug-only code: 127.0.0.1 (keep it behind #if DEBUG, D-018)."
  fail=1
fi
if grep -Eiq "($forbidden)" <<<"$(otool -L "$binary" 2>/dev/null; ls "$app/Frameworks" 2>/dev/null || true)"; then
  echo "::error::A forbidden SDK is linked or embedded."
  fail=1
fi
if /usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity' "$app/Info.plist" >/dev/null 2>&1; then
  echo "::error::Info.plist has App Transport Security exceptions."
  fail=1
fi

# Apple's privacy manifest in every bundle (D-097): the app's own code and its extensions declare no tracking and no
# collected data.
for bundle in "$app" "$app"/PlugIns/*.appex; do
  [[ -d "$bundle" ]] || continue
  manifest="$bundle/PrivacyInfo.xcprivacy"
  if [[ ! -f "$manifest" ]]; then
    echo "::error::$(basename "$bundle") has no PrivacyInfo.xcprivacy (D-097)."
    fail=1
  elif [[ "$(/usr/libexec/PlistBuddy -c 'Print :NSPrivacyTracking' "$manifest" 2>/dev/null)" != "false" ]] ||
       [[ "$(/usr/libexec/PlistBuddy -c 'Print :NSPrivacyCollectedDataTypes' "$manifest" 2>/dev/null | grep -c Dict)" != "0" ]]; then
    echo "::error::$(basename "$bundle")'s privacy manifest must say no tracking and no collected data (D-097)."
    fail=1
  fi
done

# Resource bundles: RevenueCat's declares exactly one thing, purchase history, not linked to the user, not for
# tracking, for the app's functionality: what the App Store's App Privacy answer says (D-111). Any other bundle with a
# manifest declares nothing.
pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null || true; }
for bundle in "$app"/*.bundle; do
  [[ -d "$bundle" ]] || continue
  manifest="$bundle/PrivacyInfo.xcprivacy"
  name="$(basename "$bundle")"
  if [[ "$name" == "$rc_bundle" ]]; then
    purposes="$(pb NSPrivacyCollectedDataTypes:0:NSPrivacyCollectedDataTypePurposes "$manifest" | grep -v -e 'Array {' -e '^}' | tr -d ' ')"
    if [[ "$(pb NSPrivacyTracking "$manifest")" != "false" ]] ||
       [[ "$(pb NSPrivacyCollectedDataTypes "$manifest" | grep -c Dict)" != "1" ]] ||
       [[ "$(pb NSPrivacyCollectedDataTypes:0:NSPrivacyCollectedDataType "$manifest")" != "NSPrivacyCollectedDataTypePurchaseHistory" ]] ||
       [[ "$(pb NSPrivacyCollectedDataTypes:0:NSPrivacyCollectedDataTypeLinked "$manifest")" != "false" ]] ||
       [[ "$(pb NSPrivacyCollectedDataTypes:0:NSPrivacyCollectedDataTypeTracking "$manifest")" != "false" ]] ||
       [[ "$purposes" != "NSPrivacyCollectedDataTypePurposeAppFunctionality" ]]; then
      echo "::error::$name's privacy manifest changed: it must declare purchase history only, not linked, not tracking, for app functionality (D-111). Update docs/PRIVACY.md and the App Privacy answer first."
      fail=1
    fi
  elif [[ -f "$manifest" ]] && { [[ "$(pb NSPrivacyTracking "$manifest")" == "true" ]] ||
       [[ "$(pb NSPrivacyCollectedDataTypes "$manifest" | grep -c Dict)" != "0" ]]; }; then
    echo "::error::$name's privacy manifest declares tracking or collected data (D-097)."
    fail=1
  fi
done
[[ "$fail" -eq 0 ]] && echo "Release binary passes the policy checks."
exit "$fail"
