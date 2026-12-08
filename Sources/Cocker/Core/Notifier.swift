import Foundation
import UserNotifications

/// Notifications système.
///
/// Une seule à ce jour : la VM s'est arrêtée sans que Cocker l'ait demandé.
/// Le panneau le montre aussi, mais personne ne l'ouvre pour vérifier que
/// Docker tourne encore — on s'en aperçoit d'habitude au premier `docker`
/// qui échoue.
enum Notifier {

    /// `UNUserNotificationCenter` plante hors d'un bundle `.app` (`swift run`,
    /// tests). Mieux vaut ne rien notifier que tomber.
    private static var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    /// L'autorisation est demandée au premier besoin, pas au lancement :
    /// une demande sans contexte est refusée par réflexe.
    static func post(title: String, body: String) async {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "cocker.vm.stopped",
            content: content,
            trigger: nil
        )
        try? await center.add(request)
    }
}
