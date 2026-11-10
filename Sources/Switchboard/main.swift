import AppKit
import ServiceManagement

// Command-line switches that do one job and exit:
//   --install-hooks / --remove-hooks   same installer as the settings menu
//   --open-at-login on|off             same as the "Open at login" menu item
//   --share-chats [--dry-run]          one pass of "Share chats between Claude profiles"
//   --previous-chats [--bring-over] [data dir…]
//                                      chats each profile has under an account it was signed in to before;
//                                      --bring-over lists them under the current one (quit that app first)
//   --background-work <session log>    what a Claude Code chat is waiting on: background jobs it
//                                      hasn't heard back from, chats it started, a scheduled check-in
let arguments = CommandLine.arguments
if let flag = arguments.firstIndex(of: "--background-work") {
    guard arguments.indices.contains(flag + 1) else {
        print("Usage: Switchboard --background-work <path to a Claude Code session log (.jsonl)>")
        exit(1)
    }
    let waits = BackgroundWork().state(of: arguments[flag + 1]).waits()
    for wait in waits {
        print("\(wait.kind.rawValue): \(wait.label.isEmpty ? wait.id : wait.label)  (until \(wait.until.formatted(date: .abbreviated, time: .shortened)))")
    }
    if waits.isEmpty { print("Nothing running in the background that it's waiting on.") }
    exit(0)
}
if let flag = arguments.firstIndex(of: "--previous-chats") {
    let dirs = arguments[(flag + 1)...].filter { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
    let mirror = ChatMirror()
    let found = mirror.previousAccountChats(dataDirs: dirs.isEmpty ? UnreadWatcher.dataDirectories() : dirs,
                                            transcripts: ChatMirror.transcripts())
    for previous in found {
        let count = "\(previous.files.count) chat\(previous.files.count == 1 ? "" : "s")"
        guard let profile = previous.profile else {
            print("\(previous.name): \(count) from earlier accounts (start a Code chat in it first)")
            continue
        }
        if arguments.contains("--bring-over") {
            print("\(previous.name): brought over \(mirror.bringOver(previous.files, into: profile)) of \(count)")
        } else {
            print("\(previous.name): \(count) from earlier accounts, ready to bring over")
        }
    }
    if found.isEmpty { print("No profile has chats from an earlier account to bring over.") }
    exit(0)
}
if arguments.contains("--share-chats") {
    let dryRun = arguments.contains("--dry-run")
    let profiles = ChatMirror.profiles()
    let added = ChatMirror().pass(profiles, transcripts: ChatMirror.transcripts(), dryRun: dryRun)
    for profile in profiles {
        let count = added[profile.path]?.count ?? 0
        print("\(profile.name): \(dryRun ? "would add" : "added") \(count) chat\(count == 1 ? "" : "s")  (\(profile.chatsDir.path))")
    }
    if profiles.count < 2 { print("Found \(profiles.count) Claude profile with chats; sharing needs two.") }
    exit(0)
}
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
