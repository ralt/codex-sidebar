// A single agent per Emacs process. Only opaque conversation keys travel back.
import AppKit
import UserNotifications

struct Alert: Decodable {
    let title, subtitle, body, sound, target: String

    func request() -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        if !sound.isEmpty {
            let name = sound as NSString
            let file = name.pathExtension.isEmpty ? sound + ".aiff" : sound
            content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: file))
        }
        if !target.isEmpty {
            content.categoryIdentifier = "conversation"
            content.threadIdentifier = target
        }
        // Replace stale requests for this conversation only.
        return UNNotificationRequest(identifier: target.isEmpty ? UUID().uuidString : target,
                                     content: content, trigger: nil)
    }
}

private func reply(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

final class Notifier: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()

    func applicationWillFinishLaunching(_ notification: Notification) {
        center.delegate = self
        let open = UNNotificationAction(identifier: "open", title: "Open conversation",
                                        options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "conversation", actions: [open],
                                   intentIdentifiers: [], options: [])
        ])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.dropFirst().first == "--status" {
            center.getNotificationSettings { settings in
                reply("authorization=\(settings.authorizationStatus.rawValue) alerts=\(settings.alertSetting.rawValue) sounds=\(settings.soundSetting.rawValue)")
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return
        }
        guard CommandLine.arguments.dropFirst().first == "--listen" else {
            NSApp.terminate(nil)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let decoder = JSONDecoder()
            while let line = readLine() {
                guard let alert = try? decoder.decode(Alert.self, from: Data(line.utf8))
                else { reply("failed"); continue }
                // Recheck if the user changes authorization while Emacs is open.
                self.center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    guard granted else { reply("denied"); return }
                    self.center.add(alert.request()) { error in
                        reply(error == nil ? "sent" : "failed")
                    }
                }
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.handle(action: response.actionIdentifier, content: response.notification.request.content)
            done()
        }
    }

    func handle(action: String, content: UNNotificationContent) {
        guard action == UNNotificationDefaultActionIdentifier || action == "open",
              content.categoryIdentifier == "conversation",
              content.threadIdentifier.utf8.count == 64,
              content.threadIdentifier.allSatisfy({ $0.isHexDigit }) else { return }
        if let editor = NSRunningApplication(processIdentifier: getppid()) {
            if #available(macOS 14, *) { NSApp.yieldActivation(to: editor) }
            editor.activate(options: [])
        }
        reply("open " + content.threadIdentifier)
    }
}

let app = NSApplication.shared
let delegate = Notifier()
app.delegate = delegate
app.run()
