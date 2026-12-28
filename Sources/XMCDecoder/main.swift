import Foundation
import XMCCore

// The sandboxed service: scripts/build-app.sh puts copies of it into the app, some without
// and some with access to the network. Each process serves one film.
let host = DecodingHost(.service())
host.onIdle = { _exit(0) }
host.run()
