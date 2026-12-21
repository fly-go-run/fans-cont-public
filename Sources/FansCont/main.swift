import AppKit
import Foundation

// FansCont.app's main executable.
//   FansCont                       the menu bar app (what launchd and Finder start)
//   FansCont register|unregister   manage the helper and agent registrations (`fan install` runs these)
//   FansCont status
//   FansCont render <dir>          write screenshots of the popup and icons, for design review

let arguments = Array(CommandLine.arguments.dropFirst())

if let command = arguments.first, !command.hasPrefix("-") {
  switch command {
  case "render":
    guard arguments.count == 2 else {
      CommandLineTool.fail("usage: FansCont render <output-dir>")
      exit(2)
    }
    exit(Renderer.run(outputDirectory: URL(fileURLWithPath: arguments[1])))
  default:
    exit(CommandLineTool.run(command))
  }
}

// No command (Finder and launchd may pass flags like -psn_… or -NSDocument…): run as the menu bar app.
FansContApp.main()
