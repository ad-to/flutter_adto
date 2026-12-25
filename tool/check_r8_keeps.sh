#!/usr/bin/env bash
# Fail when a release APK lost anything that the Samsung or Xiaomi referrer
# reader (app/adto/core/InstallReferrers.kt) looks up by name. Build the APK
# with R8 on and both store libraries added. One script for every AdTo SDK;
# flutter_adto holds the original.
#
#   tool/check_r8_keeps.sh path/to/app-release.apk [module-folder]
#
# The module folder holds src/main with InstallReferrers.kt; without it,
# android/ beside this script.
set -euo pipefail
apk="${1:?usage: $0 app-release.apk [module-folder]}"
here="$(cd "$(dirname "$0")/.." && pwd)"
module="${2:-$here/android}"
source_file="$(find "$module/src/main" -name InstallReferrers.kt)"
analyzer="$(command -v apkanalyzer || echo "${ANDROID_HOME:?set ANDROID_HOME}/cmdline-tools/latest/bin/apkanalyzer")"

# One "<C|M|F> <class and member>" line for everything the APK's dex defines.
dex="$("$analyzer" dex packages --defined-only "$apk" | awk -F'\t' '{ print substr($1, 1, 1), $NF }')"

samsung=com.samsung.android.sdk.sinstallreferrer.api
xiaomi=com.miui.referrer.api
expected="
C $samsung.InstallReferrerClient
M $samsung.InstallReferrerClient $samsung.InstallReferrerClient\$Builder newBuilder(android.content.Context)
M $samsung.InstallReferrerClient void startConnection($samsung.InstallReferrerStateListener)
M $samsung.InstallReferrerClient $samsung.ReferrerDetails getInstallReferrer()
M $samsung.InstallReferrerClient void endConnection()
M $samsung.InstallReferrerClient\$Builder $samsung.InstallReferrerClient build()
C $samsung.InstallReferrerStateListener
M $samsung.InstallReferrerStateListener void onInstallReferrerSetupFinished(int)
M $samsung.InstallReferrerStateListener void onInstallReferrerServiceDisconnected()
M $samsung.ReferrerDetails java.lang.String getInstallReferrer()
M $samsung.ReferrerDetails long getReferrerClickTimestampSeconds()
M $samsung.ReferrerDetails long getInstallBeginTimestampSeconds()
C $xiaomi.GetAppsReferrerClient
F $xiaomi.GetAppsReferrerClient $xiaomi.GetAppsReferrerClient\$Companion Companion
M $xiaomi.GetAppsReferrerClient void startConnection($xiaomi.GetAppsReferrerStateListener)
M $xiaomi.GetAppsReferrerClient $xiaomi.GetAppsReferrerDetails getInstallReferrer()
M $xiaomi.GetAppsReferrerClient void endConnection()
M $xiaomi.GetAppsReferrerClient\$Companion $xiaomi.GetAppsReferrerClient\$Builder newBuilder(android.content.Context)
M $xiaomi.GetAppsReferrerClient\$Builder $xiaomi.GetAppsReferrerClient build()
C $xiaomi.GetAppsReferrerStateListener
M $xiaomi.GetAppsReferrerStateListener void onGetAppsReferrerSetupFinished(int)
M $xiaomi.GetAppsReferrerStateListener void onGetAppsServiceDisconnected()
M $xiaomi.GetAppsReferrerDetails java.lang.String getInstallReferrer()
M $xiaomi.GetAppsReferrerDetails java.lang.String getInstallVersion()
M $xiaomi.GetAppsReferrerDetails long getReferrerClickTimestampSeconds()
M $xiaomi.GetAppsReferrerDetails long getInstallBeginTimestampSeconds()
M $xiaomi.GetAppsReferrerDetails long getReferrerClickTimestampServerSeconds()
M $xiaomi.GetAppsReferrerDetails long getInstallBeginTimestampServerSeconds()
"
# The class names the reader asks for, read from its source, so a changed
# name cannot pass here while the app asks for another one.
asked="$(sed -nE 's/^ *(clientClass|listenerClass) = "([^"]+)",$/C \2/p' "$source_file")"
[ "$(wc -l <<<"$asked")" -eq 4 ] || { echo "expected 4 class names in $source_file" >&2; exit 2; }

missing=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  grep -qxF -- "$line" <<<"$dex" || { echo "missing from the APK: $line"; missing=$((missing + 1)); }
done <<<"$expected
$asked"

if [ "$missing" -gt 0 ]; then
  echo "$missing missing: a release build loses the store referrer" >&2
  exit 1
fi
echo "the APK keeps what the Samsung and Xiaomi referrer readers use"
