import Foundation
import SafarierCore

let environment = ProcessInfo.processInfo.environment
MainActor.assumeIsolated {
    if environment["SAFARIER_MANAGED_ID"] != nil || environment["SAFARIER_RUNNER"] != nil {
        RunnerMain.start(arguments: Array(CommandLine.arguments.dropFirst()))
    }
    guard CommandLine.arguments.dropFirst().allSatisfy({ $0.hasPrefix("-psn_") }) ||
          CommandLine.arguments.dropFirst().first?.hasPrefix("-NS") == true ||
          CommandLine.arguments.dropFirst().first?.hasPrefix("-Apple") == true else { exit(64) }
    ManagerGUI.start()
}
