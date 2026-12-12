import Foundation
import SwiftUI

/// Abrir una página de ghosty.studio YA con la sesión puesta (gs `POST api/v2/me/web-link`
/// `{next}` → `{url}`, de un solo uso y 60 s). Sin esto, Safari pedía entrar otra vez.
/// Ligas de otros dominios, o si gs falla, se abren tal cual.
enum WebLink {
    /// La liga con sesión para `url`, o la misma `url` si no es de ghosty.studio o gs no contestó.
    static func resolve(_ url: URL) async -> URL {
        guard let host = url.host, let base = Session.base.host,
              host == base || host == base.replacingOccurrences(of: "www.", with: ""),
              !DemoData.encendido else { return url }
        var next = url.path.isEmpty ? "/" : url.path
        if let q = url.query, !q.isEmpty { next += "?\(q)" }
        do {
            var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/web-link"))
            req.httpMethod = "POST"
            req.assumesHTTP3Capable = false
            req.timeoutInterval = 10
            req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["next": next])
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard ((resp as? HTTPURLResponse)?.statusCode ?? 0) / 100 == 2,
                  let j = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let s = j["url"] as? String, let signed = URL(string: s) else { return url }
            return signed
        } catch {
            return url
        }
    }

    /// Abre `url` con la sesión puesta (si es de ghosty.studio).
    @MainActor
    static func open(_ url: URL, with openURL: OpenURLAction) {
        Task { openURL(await resolve(url)) }
    }
}
