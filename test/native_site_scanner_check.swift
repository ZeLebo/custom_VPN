import AppKit
import Foundation
@main struct ScannerCheck {
 @MainActor static func main() throws {
  _ = NSApplication.shared
  NSApp.setActivationPolicy(.prohibited); NSApp.finishLaunching()
  let scanner = NativeSiteScanner()
  var done = false; var failed = false
  let url = URL(string: CommandLine.arguments[1])!
  scanner.scan(url: url, proxyPort: UInt16(CommandLine.arguments[2])!, password: CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : nil) { result in
   switch result {
   case .success(let value):
    print(String(data: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), encoding: .utf8)!)
   case .failure(let error): fputs(error.localizedDescription + "\n", stderr); failed = true
   }
   done = true
  }
  let end = Date().addingTimeInterval(22)
  while !done && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
  if !done || failed { exit(1) }
 }
}
