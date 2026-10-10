import AppKit
import ServiceManagement

// Command-line switches that do one job and exit:
//   --install-hooks / --remove-hooks   same installer as the settings menu
//   --open-at-login on|off             same as the "Open at login" menu item
let arguments = CommandLine.arguments
if arguments.contains("--install-hooks") || arguments.contains("--remove-hooks") {
    print(arguments.contains("--install-hooks") ? HookInstaller.install() : HookInstaller.uninstall())
    exit(0)
}
if let flag = arguments.firstIndex(of: "--open-at-login") {
    let on = arguments.indices.contains(flag + 1) ? arguments[flag + 1] != "off" : true
    do {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        print("Open at login: \(SMAppService.mainApp.status == .enabled ? "on" : "off")")
        exit(0)
    } catch {
        print("Couldn't change Open at login: \(error.localizedDescription)")
        exit(1)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
