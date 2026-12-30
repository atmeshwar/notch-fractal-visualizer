import Foundation
import AppKit

let config = AppConfig.parse(arguments: CommandLine.arguments)
let app = NSApplication.shared
let delegate = AppDelegate(config: config)
app.delegate = delegate
app.run()
