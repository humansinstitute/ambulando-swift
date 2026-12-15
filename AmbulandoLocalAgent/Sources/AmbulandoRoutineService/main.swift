import AmbulandoLocalAgent
import Foundation

let delegate = RoutineServiceListener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
