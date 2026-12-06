import Foundation
import Observation

/// Los avisos push que cada persona puede apagar SÓLO para sí (gs `api/v2/me/push-prefs`).
/// Hoy hay uno: `venta` («💰 <agente> cerró una venta», con el sonido `venta.caf`). Apagarlo no
/// cambia nada para el resto del equipo.
struct PushPref: Equatable, Sendable, Identifiable {
    var kind: String
    var label: String
    var enabled: Bool
    var id: String { kind }

    init?(_ j: [String: Any]) {
        guard let kind = j["kind"] as? String else { return nil }
        self.kind = kind
        label = j["label"] as? String ?? kind
        enabled = j["enabled"] as? Bool ?? true
    }
}

/// El cliente de `/me/push-prefs`: GET para leer, PUT `{ kind: Bool }` para cambiar. Las dos
/// contestan la lista completa.
enum PushPrefsAPI {
    private static var url: URL { Session.base.appendingPathComponent("api/v2/me/push-prefs") }

    static func load() async throws -> [PushPref] {
        try await request(method: "GET", body: nil)
    }

    static func save(kind: String, enabled: Bool) async throws -> [PushPref] {
        try await request(method: "PUT", body: [kind: enabled])
    }

    private static func request(method: String, body: [String: Any]?) async throws -> [PushPref] {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) }
        catch { throw GhostyAPI.Fallo.mensaje("Sin conexión. Inténtalo de nuevo.") }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            throw GhostyAPI.Fallo.mensaje((j["detalle"] as? String) ?? (j["error"] as? String) ?? "El servidor contestó \(code).")
        }
        return ((j["prefs"] as? [[String: Any]]) ?? []).compactMap(PushPref.init)
    }
}

/// Lo que pinta el switch de Perfil. En demo no toca la red ni enseña nada.
@MainActor @Observable
final class PushPrefsStore {
    static let shared = PushPrefsStore()

    /// `nil` hasta leerlas (sin sesión o si gs falla): entonces Perfil no enseña el switch.
    private(set) var prefs: [PushPref]?
    var error: String?
    @ObservationIgnored private var savesInFlight = 0

    func pref(_ kind: String) -> PushPref? { prefs?.first { $0.kind == kind } }

    func load() async {
        if DemoData.encendido { return }
        do {
            let loaded = try await PushPrefsAPI.load()
            // Una lectura que llega tarde no pisa un toque que aún se está guardando.
            if savesInFlight == 0 { prefs = loaded }
            error = nil
        } catch {
            self.error = (error as? GhostyAPI.Fallo)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// Optimista: cambia ya y, si gs dice que no, regresa a lo de antes.
    func set(_ kind: String, enabled: Bool) async {
        guard let i = prefs?.firstIndex(where: { $0.kind == kind }), prefs?[i].enabled != enabled else { return }
        prefs?[i].enabled = enabled
        savesInFlight += 1
        defer { savesInFlight -= 1 }
        do {
            let saved = try await PushPrefsAPI.save(kind: kind, enabled: enabled)
            // Sólo el último toque pinta lo que contestó gs.
            if savesInFlight == 1 { prefs = saved }
            error = nil
        } catch {
            if savesInFlight == 1, let j = prefs?.firstIndex(where: { $0.kind == kind }) {
                prefs?[j].enabled = !enabled
            }
            self.error = (error as? GhostyAPI.Fallo)?.localizedDescription ?? error.localizedDescription
        }
    }
}
