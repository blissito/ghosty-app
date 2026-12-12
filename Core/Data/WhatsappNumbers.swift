import Foundation
import Observation

/// Un número de WhatsApp Business del agente (gs `api/v2/agents/:id/whatsapp`). El número se
/// parea en la web (Sales); aquí sólo se elige si ESTE agente lo contesta.
struct WhatsappNumber: Identifiable, Equatable, Sendable {
    let id: String
    var label: String
    var phoneNumber: String?
    /// Lo contesta este agente.
    var mine: Bool
    /// Ligado a este agente pero sin contestar: sólo registra.
    var recordsOnly: Bool
    /// Lo contesta otro agente.
    var takenByOther: Bool

    init?(_ j: [String: Any]) {
        guard let id = j["id"] as? String else { return nil }
        self.id = id
        label = j["label"] as? String ?? id
        phoneNumber = j["phoneNumber"] as? String
        mine = j["mine"] as? Bool ?? false
        recordsOnly = j["recordsOnly"] as? Bool ?? false
        takenByOther = j["takenByOther"] as? Bool ?? false
    }

    init(id: String, label: String, phoneNumber: String?, mine: Bool, recordsOnly: Bool = false, takenByOther: Bool = false) {
        self.id = id; self.label = label; self.phoneNumber = phoneNumber
        self.mine = mine; self.recordsOnly = recordsOnly; self.takenByOther = takenByOther
    }
}

/// El cliente de `/agents/:id/whatsapp`: GET lee, PATCH `{numberId, on, take?}` prende o apaga
/// uno. Las dos contestan la lista completa y la liga para conectar números en la web.
enum WhatsappAPI {
    enum Failure: LocalizedError, Equatable {
        /// 409: el número lo contesta otro agente; se reenvía con `take: true` si la persona acepta.
        case taken
        case message(String)
        var errorDescription: String? {
            switch self {
            case .taken: "Ese número lo contesta otro agente."
            case .message(let m): m
            }
        }
    }

    struct Snapshot: Sendable {
        var numbers: [WhatsappNumber]
        /// La página de Canales del agente en la web. `nil` si la cuenta no tiene Sales: la web
        /// mandaría a comprar fuera de la tienda (guía 3.1.1 de Apple), así que no se enlaza.
        var connectUrl: URL?
    }

    private static func url(_ agentID: String) -> URL {
        Session.base.appendingPathComponent("api/v2/agents/\(agentID)/whatsapp")
    }

    static func load(agentID: String) async throws -> Snapshot {
        try await request(agentID, method: "GET", body: nil)
    }

    static func toggle(agentID: String, numberId: String, on: Bool, take: Bool = false) async throws -> Snapshot {
        var body: [String: Any] = ["numberId": numberId, "on": on]
        if take { body["take"] = true }
        return try await request(agentID, method: "PATCH", body: body)
    }

    private static func request(_ agentID: String, method: String, body: [String: Any]?) async throws -> Snapshot {
        var req = URLRequest(url: url(agentID))
        req.httpMethod = method
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) }
        catch { throw Failure.message("Sin conexión. Inténtalo de nuevo.") }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            if code == 409 || (j["error"] as? String) == "taken" { throw Failure.taken }
            if code == 404 { throw Failure.message("No encontramos ese número para este agente.") }
            throw Failure.message((j["detalle"] as? String) ?? (j["error"] as? String) ?? "El servidor contestó \(code).")
        }
        let numbers = ((j["numbers"] as? [[String: Any]]) ?? []).compactMap(WhatsappNumber.init)
        return Snapshot(numbers: numbers, connectUrl: (j["connectUrl"] as? String).flatMap(URL.init(string:)))
    }
}

/// Lo que pinta la pantalla «Canales · WhatsApp» de un agente. En demo no toca la red.
@MainActor @Observable
final class WhatsappNumbersStore {
    let agentID: String
    /// `nil` mientras carga la primera vez.
    private(set) var numbers: [WhatsappNumber]?
    private(set) var connectUrl: URL?
    var error: String?
    @ObservationIgnored private var savesInFlight = 0

    init(agentID: String) { self.agentID = agentID }

    func load() async {
        if DemoData.encendido {
            if numbers == nil {
                // `GHOSTY_DEMO_WA=vacio` deja la lista vacía para ver la invitación a conectar.
                numbers = Gancho.valor("GHOSTY_DEMO_WA") == "vacio" ? [] : [
                    WhatsappNumber(id: "demo-wa-1", label: "Ventas", phoneNumber: "+52 55 1234 5678", mine: true),
                    WhatsappNumber(id: "demo-wa-2", label: "Soporte", phoneNumber: "+52 55 8765 4321", mine: false, recordsOnly: true),
                    WhatsappNumber(id: "demo-wa-3", label: "Sucursal Centro", phoneNumber: "+52 33 5555 0101", mine: false, takenByOther: true),
                ]
                // `GHOSTY_DEMO_WA_SIN_SALES=1`: cuenta sin Sales, sin liga a la web.
                connectUrl = Gancho.valor("GHOSTY_DEMO_WA_SIN_SALES") == "1" ? nil
                    : Session.base.appendingPathComponent("app/agents/demo-1/canales")
            }
            return
        }
        do {
            let s = try await WhatsappAPI.load(agentID: agentID)
            // Una lectura que llega tarde no pisa un toque que aún se está guardando.
            if savesInFlight == 0 { numbers = s.numbers; connectUrl = s.connectUrl }
            error = nil
        } catch {
            self.error = error.localizedDescription
            if numbers == nil { numbers = [] }
        }
    }

    /// Optimista: cambia ya y, si gs dice que no, regresa a lo de antes. Devuelve `.taken` si el
    /// número es de otro agente y hay que preguntar antes de quitárselo.
    @discardableResult
    func set(_ numberId: String, on: Bool, take: Bool = false) async -> WhatsappAPI.Failure? {
        guard let i = numbers?.firstIndex(where: { $0.id == numberId }) else { return nil }
        let before = numbers![i]
        numbers?[i].mine = on
        if on { numbers?[i].takenByOther = false; numbers?[i].recordsOnly = false }
        if DemoData.encendido { return nil }
        savesInFlight += 1
        defer { savesInFlight -= 1 }
        do {
            let s = try await WhatsappAPI.toggle(agentID: agentID, numberId: numberId, on: on, take: take)
            // Sólo el último toque pinta lo que contestó gs.
            if savesInFlight == 1 { numbers = s.numbers; connectUrl = s.connectUrl }
            error = nil
            return nil
        } catch let f as WhatsappAPI.Failure {
            if let j = numbers?.firstIndex(where: { $0.id == numberId }) { numbers?[j] = before }
            if f == .taken {
                if let j = numbers?.firstIndex(where: { $0.id == numberId }) { numbers?[j].takenByOther = true }
            } else {
                error = f.localizedDescription
            }
            return f
        } catch {
            if let j = numbers?.firstIndex(where: { $0.id == numberId }) { numbers?[j] = before }
            self.error = error.localizedDescription
            return .message(error.localizedDescription)
        }
    }
}
