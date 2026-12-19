import AmbulandoLocalAgent
import Foundation
import Security

guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { exit(1) }

let delegate = RoutineServiceListener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
