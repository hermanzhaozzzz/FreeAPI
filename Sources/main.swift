import AppKit

if CommandLine.arguments.dropFirst().first == "--claim-port" {
    let args = CommandLine.arguments
    guard args.count == 5, let port = Int(args[2]),
          let ownerPID = pid_t(args[3]), let guardianPID = pid_t(args[4]) else { exit(2) }
    do {
        try PortChecker.claim(port, ownerPID: ownerPID, guardianPID: guardianPID)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)

withExtendedLifetime(delegate) {
    application.run()
}
