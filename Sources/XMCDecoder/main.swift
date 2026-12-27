import Foundation
import XMCCore

// The sandboxed service: scripts/build-app.sh puts it into the app twice, once without and once
// with access to the network.
let host = DecodingHost(.service())
host.run()
