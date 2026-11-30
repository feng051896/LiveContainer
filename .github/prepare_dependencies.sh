# download openssl
curl -LO https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.5000/OpenSSL.xcframework.zip
unzip OpenSSL.xcframework.zip
rm OpenSSL.xcframework.zip
mv OpenSSL.xcframework Dependencies/OpenSSL.xcframework

# Temporary: xcpretty on the Xcode 27 runner drops compiler diagnostics, so replace it with a
# pass-through so the raw xcodebuild output (including the real error) ends up in the job log.
# This only affects the CI runner and will be reverted once the failure is diagnosed.
XCPRETTY_PATH=$(command -v xcpretty || true)
if [ -n "$XCPRETTY_PATH" ]; then
  printf '#!/bin/sh\nexec cat\n' > /tmp/xcpretty_passthrough
  chmod +x /tmp/xcpretty_passthrough
  cp /tmp/xcpretty_passthrough "$XCPRETTY_PATH" 2>/dev/null || sudo cp /tmp/xcpretty_passthrough "$XCPRETTY_PATH"
fi