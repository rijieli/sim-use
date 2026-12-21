#!/bin/sh
set -eu
OBJC_B64=$(/usr/bin/base64 < "$1" | /usr/bin/tr -d '\n')
ROUTES_B64=$(/usr/bin/base64 < "$2" | /usr/bin/tr -d '\n')
[ -n "$OBJC_B64" ] && [ -n "$ROUTES_B64" ]
cat > "$3" <<EOF
import Foundation
enum EmbeddedRunner {
    static let objcSource = String(decoding: Data(base64Encoded: "$OBJC_B64")!, as: UTF8.self)
    static let routesSource = String(decoding: Data(base64Encoded: "$ROUTES_B64")!, as: UTF8.self)
}
EOF
