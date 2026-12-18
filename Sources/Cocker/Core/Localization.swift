import SwiftUI

/// Traduction de clés calculées à l'exécution.
///
/// Piège de SwiftUI : `Text("literal")` passe par `LocalizedStringKey` et se
/// traduit, mais `Text(uneVariable)` prend la surcharge `StringProtocol` et
/// affiche la chaîne telle quelle. Les libellés qui viennent des modèles —
/// l'état d'un conteneur, le nom d'un outil — sont des variables : il faut
/// dire explicitement que ce sont des clés.
extension Text {
    init(key: String) {
        self.init(LocalizedStringKey(key))
    }
}

/// Traduit une clé dans une locale imposée.
///
/// Sert aux quelques endroits où le texte est composé avant d'être affiché et
/// ne peut donc pas passer par `Text`. On vise explicitement le `.lproj`
/// demandé plutôt que de s'en remettre à `AppleLanguages`, que Foundation met
/// en cache et qui ne suivrait pas un changement de langue à chaud.
func localized(_ key: String, _ locale: Locale) -> String {
    let fallback = Bundle.main.localizedString(forKey: key, value: key, table: nil)

    guard let code = locale.language.languageCode?.identifier,
        let bundle = LocalizationBundles.shared.bundle(for: code)
    else { return fallback }

    // La valeur de repli est la clé, pas `fallback` : celui-ci vient de la
    // langue du système. Sur un Mac en français réglé sur l'anglais, une clé
    // absente de `en.lproj` — elles le sont toutes, l'anglais *est* la clé —
    // ressortait en français.
    return bundle.localizedString(forKey: key, value: key, table: nil)
}

/// Cache des bundles `.lproj`.
///
/// `localized(_:_:)` est appelé pendant la mise en page — une fois par ligne de
/// conteneur, à chaque rafraîchissement. Retrouver le `.lproj` à chaque appel
/// voulait dire une recherche sur le disque par ligne affichée.
private final class LocalizationBundles: @unchecked Sendable {
    static let shared = LocalizationBundles()

    private let lock = NSLock()
    private var cache: [String: Bundle?] = [:]

    func bundle(for code: String) -> Bundle? {
        lock.lock()
        defer { lock.unlock() }

        if let known = cache[code] { return known }

        let found = Bundle.main.path(forResource: code, ofType: "lproj").flatMap(Bundle.init(path:))
        cache[code] = found
        return found
    }
}
