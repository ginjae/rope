import AppKit
import Foundation
import SwiftUI

if CommandLine.arguments.dropFirst().first == "--askpass" {
    let prompt = CommandLine.arguments.dropFirst(2).joined(separator: " ")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.messageText = "SSH Authentication"
    alert.informativeText = prompt
    let confirmation = prompt.contains("(yes/no") || prompt.contains("yes/no/")
    alert.addButton(withTitle: confirmation ? "Connect" : "Continue")
    alert.addButton(withTitle: "Cancel")
    var field: NSSecureTextField?
    if !confirmation {
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        input.placeholderString = "Password or key passphrase"
        alert.accessoryView = input; field = input
        alert.window.initialFirstResponder = input
    }
    app.activate(ignoringOtherApps: true)
    if alert.runModal() == .alertFirstButtonReturn {
        let answer = confirmation ? "yes" : (field?.stringValue ?? "")
        FileHandle.standardOutput.write(Data((answer + "\n").utf8))
        exit(0)
    }
    exit(1)
} else {
    RopeApp.main()
}
