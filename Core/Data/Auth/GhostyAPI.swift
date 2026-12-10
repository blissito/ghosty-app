import Foundation

/// El cliente de ghosty.studio con la sesión de la persona.
///
/// Es lo que sustituye a teclear un token y un id de agente: el servidor sabe qué
/// agentes tiene esta cuenta y devuelve con qué conectarse a cada uno.
enum GhostyAPI {

    struct Flota {
        var correo: String?
        var agentes: [AgentAccount]
        /// Hay un agente ACP sin token de conexión: existe pero no se le puede hablar.
        var faltanTokens: Bool
        /// Por qué no se enroló uno, cuando la cuenta venía vacía.
        var motivoSinAgente: String?
    }

    enum Fallo: LocalizedError {
        case servidor(Int)
        /// Lo que dijo el servidor, para enseñarlo tal cual.
        case mensaje(String)
        var errorDescription: String? {
            switch self {
            case .servidor(let c): "El servidor contestó \(c)."
            case .mensaje(let m):  m
            }
        }
    }

    /// Un archivo de la cuenta, ya en el almacenamiento de gs.
    struct ArchivoRemoto {
        var id: String
        var nombre: String
        var mime: String
        var bytes: Int
        /// ⚠️ FIRMADA y caduca a las 6 h. No se guarda como si fuera permanente: para un
        /// archivo viejo hay que volver a pedirla con `urlDe(id:)`.
        var url: String
    }

    /// Cuánto lleva usado la cuenta. El tope viene del SERVIDOR a propósito: un número
    /// dentro de un binario tarda días en poder corregirse.
    struct Almacenamiento {
        var usados: Int
        var tope: Int
        var tier: String

        var fraccion: Double { tope > 0 ? min(1, Double(usados) / Double(tope)) : 0 }
        var texto: String {
            let f = ByteCountFormatter()
            f.countStyle = .file
            return "\(f.string(fromByteCount: Int64(usados))) de \(f.string(fromByteCount: Int64(tope)))"
        }
    }

    /// Sube un archivo al almacenamiento de la CUENTA.
    ///
    /// ⚠️ Ya no va a la caja del agente. Un adjunto vivía sólo en `/data/work/adjuntos/`, y
    /// el janitor recicla esa caja a las 72 h dormida y la repone vacía: el archivo
    /// desaparecía sin que nada lo dijera. Aquí cuelga de la cuenta y sobrevive.
    static func subir(_ adjunto: Adjunto, sesion: String?, agente: String?) async throws -> ArchivoRemoto {
        var c = URLComponents(url: Session.base.appendingPathComponent("api/v2/me/files"),
                              resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "nombre", value: adjunto.nombre)]
            + (sesion.map { [URLQueryItem(name: "sesion", value: $0)] } ?? [])
            + (agente.map { [URLQueryItem(name: "agente", value: $0)] } ?? [])
            // Cómo se PINTA, para poder rehidratar su reproductor al recargar el hilo.
            + (metaDe(adjunto).map { [URLQueryItem(name: "meta", value: $0)] } ?? [])

        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        req.setValue(adjunto.mime, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 180

        let (datos, resp) = try await URLSession.shared.upload(for: req, from: adjunto.datos)
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
        guard codigo == 200, let j, let id = j["id"] as? String, let url = j["url"] as? String else {
            // El mensaje del servidor se enseña TAL CUAL: sabe si fue el tamaño, el tope de
            // la conversación o el almacenamiento lleno, y la app no.
            throw Fallo.mensaje((j?["error"] as? String) ?? "No pude subir «\(adjunto.nombre)».")
        }
        return ArchivoRemoto(id: id,
                             nombre: (j["name"] as? String) ?? adjunto.nombre,
                             mime: (j["mime"] as? String) ?? adjunto.mime,
                             bytes: (j["size"] as? Int) ?? adjunto.datos.count,
                             url: url)
    }

    /// Lo que hace falta para volver a dibujar este adjunto sin tener sus bytes.
    ///
    /// ⚠️ La onda se manda YA REMUESTREADA a las barras que se pintan, un byte por barra:
    /// la cruda son ~17 muestras por segundo, o sea mil floats por minuto que nadie va a
    /// dibujar. Guardar el dato de PANTALLA es además lo que deja que quepa en un query
    /// param — el cuerpo del POST son los bytes del archivo y ya está ocupado.
    private static func metaDe(_ a: Adjunto) -> String? {
        guard let segundos = a.segundos else { return nil }
        var meta: [String: Any] = ["segundos": segundos]
        if let onda = a.onda, !onda.isEmpty {
            let barras = NotaDeVoz.remuestrear(onda, a: NotaDeVoz.numeroDeBarras)
            meta["onda"] = Data(barras.map { UInt8(max(0, min(255, $0 * 255))) }).base64EncodedString()
        }
        guard let d = try? JSONSerialization.data(withJSONObject: meta) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Las apps que el agente puede usar en tu nombre.
    ///
    /// ⚠️ Devuelve `nil` —no una lista vacía— cuando el servidor todavía no tiene el
    /// endpoint. La diferencia es la pantalla entera: vacía significa "no has conectado
    /// nada", y `nil` significa "esto no existe todavía", que es cuando NO hay que enseñar
    /// la entrada. Una pantalla que se abre para explicar por qué está vacía es justo lo
    /// que quitamos de esta app hace unas horas.
    static func conectores() async -> RespuestaDeConectores {
        var c = URLComponents(url: Session.base.appendingPathComponent("api/v2/me/connectors"),
                              resolvingAgainstBaseURL: false)!
        // gs localiza textos (intro, manage) con `?lang=` y sin él responde en español.
        // ⚠️ Sólo se manda si la app DE VERDAD está en inglés: sin `en.lproj`, iOS reporta
        // la región de desarrollo («en») aunque toda la interfaz sea español.
        if Bundle.main.path(forResource: "en", ofType: "lproj") != nil,
           Bundle.main.preferredLocalizations.first == "en" {
            c.queryItems = [URLQueryItem(name: "lang", value: "en")]
        }
        guard let url = c.url else { return .sinSoporte }
        var req = URLRequest(url: url)
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return .sinSoporte }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        guard let (datos, resp) = try? await URLSession.shared.data(for: req) else {
            return .fallo("Sin conexión. Inténtalo de nuevo.")
        }
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // ⚠️ 404 y "se cayó" NO son lo mismo, y hasta ahora degradaban igual y en silencio.
        // 404 = este servidor todavía no sirve integraciones, y la pantalla lo dice con
        // calma; cualquier otro error es un fallo que hay que contar, o la persona ve su
        // conector desaparecer y cree que se desconectó solo.
        if codigo == 404 { return .sinSoporte }
        guard codigo == 200,
              let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let lista = j["connectors"] as? [[String: Any]]
        else { return .fallo("No pude leer tus integraciones (\(codigo)).") }

        return .servidos(lista.compactMap(Conector.desdeJSON))
    }

    /// Lo que contestó gs al conectar el MCP de la persona («Tu sistema»).
    enum ResultadoMCP: Sendable {
        /// Quedó agregado al agente con este nombre.
        case agregado(String)
        /// El MCP pide OAuth: abrir esta URL en `ASWebAuthenticationSession`.
        case autorizar(URL)
        /// Lo que dijo el servidor, tal cual.
        case fallo(String)
    }

    /// Conecta un servidor MCP remoto al agente. `origin: "app"` hace que el OAuth vuelva a
    /// `com.fixtergeek.ghostyapp://conector?conector=mcp&estado=…&mcp=<name>`.
    static func conectarMCP(agente: String, nombre: String, url: String, token: String?) async -> ResultadoMCP {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/agents/\(agente)/mcp/connect"))
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = false
        // El servidor sondea el MCP antes de contestar: más holgura que una lectura.
        req.timeoutInterval = 45
        guard let bearer = try? await Session.accessToken() else { return .fallo("Tu sesión expiró. Vuelve a entrar.") }
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["name": nombre, "url": url, "origin": "app"]
        if let token, !token.isEmpty { body["token"] = token }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (datos, resp) = try? await URLSession.shared.data(for: req) else {
            return .fallo("Sin conexión. Inténtalo de nuevo.")
        }
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
        if codigo == 200 {
            if let s = j?["authorizeUrl"] as? String, let u = URL(string: s) { return .autorizar(u) }
            if let added = j?["added"] as? String { return .agregado(added) }
        }
        if let e = j?["error"] as? String { return .fallo(e) }
        if codigo == 404 { return .fallo("No encontré a tu agente.") }
        return .fallo("No pude conectar tu sistema (\(codigo)).")
    }

    /// Dónde mandar el navegador para conectar uno.
    static func urlDeConexion(_ id: String) async -> URL? {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/connectors/\(id)/start"))
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return nil }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (datos, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let s = j["url"] as? String
        else { return nil }
        return URL(string: s)
    }

    /// La extensión «Ghosty» en el Chrome de la COMPU de la persona (no el del iPhone).
    struct BrowserStatus: Equatable {
        var connected: Bool
        var email: String?
    }

    /// `GET /api/browser/call`: gs acepta el bearer OAuth de las apps first-party.
    /// ⚠️ Durante un deploy blue/green de gs dice «no conectado» unos segundos: un «no» se
    /// reintenta una vez antes de creerlo. `nil` = no se pudo preguntar (no es «desconectado»).
    static func browserStatus() async -> BrowserStatus? {
        var last: BrowserStatus?
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            var req = URLRequest(url: Session.base.appendingPathComponent("api/browser/call"))
            req.assumesHTTP3Capable = false
            guard let token = try? await Session.accessToken() else { return nil }
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            guard let (datos, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
            else { continue }
            let s = BrowserStatus(connected: j["connected"] as? Bool ?? false, email: j["email"] as? String)
            if s.connected { return s }
            last = s
        }
        return last
    }

    /// Desconecta. `aviso` trae lo que la persona tenga que ir a hacer por su cuenta —hoy,
    /// que la llave siguió viva porque no se pudo revocar—. Silenciarlo dejaría creer que
    /// desconectar ya lo resolvió todo.
    @discardableResult
    static func desconectar(_ id: String) async -> (ok: Bool, aviso: String?) {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/connectors/\(id)"))
        req.httpMethod = "DELETE"
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return (false, nil) }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (datos, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200
        else { return (false, nil) }
        let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
        return (true, j?["aviso"] as? String)
    }

    /// Borra la cuenta entera en el servidor. Apple lo exige para publicar (5.1.1(v)).
    ///
    /// Devuelve el aviso a enseñar si NO se pudo. El 409 `espacio_compartido` no es un
    /// fallo: la persona es dueña de un espacio de equipo y eso no se arrastra desde un
    /// botón del teléfono; se le manda a la web.
    static func borrarCuenta() async -> String? {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me"))
        req.httpMethod = "DELETE"
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return "Tu sesión expiró. Vuelve a entrar." }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (datos, resp) = try? await URLSession.shared.data(for: req) else {
            return "Sin conexión. Inténtalo de nuevo."
        }
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if codigo == 200 { return nil }
        let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
        if codigo == 409, j?["error"] as? String == "espacio_compartido" {
            return "Eres dueño de un espacio con más personas. Bórralo o transfiérelo desde ghosty.studio y vuelve a intentarlo."
        }
        return "No pude borrar la cuenta (\(codigo)). Inténtalo más tarde."
    }

    /// Transcribe un audio con el whisper de la flota.
    ///
    /// ⚠️ Bytes CRUDOS, no base64. El endpoint de partner que ya existía usa base64 porque
    /// su firma HMAC se calcula sobre el cuerpo como texto y un binario no sobrevive ese
    /// viaje; con bearer esa restricción no aplica.
    ///
    /// ⚠️ Timeout generoso a propósito: la caja de whisper vive HIBERNADA y la despierta el
    /// proxy, así que la primera transcripción tras un rato tarda unos segundos. Darla por
    /// fallida ahí sería tirar la nota justo en el caso más común —la primera del día—.
    ///
    /// Devuelve `nil` si no se pudo: es best-effort, el audio viaja igual y el turno lo dice.
    static func transcribir(_ audio: Data, mime: String, lang: String = "es") async -> String? {
        var c = URLComponents(url: Session.base.appendingPathComponent("api/v2/me/stt"),
                              resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "lang", value: lang)]
        guard let url = c.url, let token = try? await Session.accessToken() else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 150

        guard let (datos, resp) = try? await URLSession.shared.upload(for: req, from: audio),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let texto = j["text"] as? String
        else {
            EasyBitsClient.diag("[voz] no se pudo transcribir")
            return nil
        }
        let limpio = texto.trimmingCharacters(in: .whitespacesAndNewlines)
        return limpio.isEmpty ? nil : limpio
    }

    /// Un archivo de la cuenta, con lo que hace falta para volver a pintarlo.
    struct ArchivoDeSesion: Sendable {
        let id: String
        let nombre: String
        let mime: String
        let bytes: Int
        let segundos: Double?
        let onda: [Float]?
        /// `"agente"` si lo ENTREGÓ el agente (gs lo marca en `meta`); `nil` si lo subió
        /// la persona. Es lo que decide si vuelve como tarjeta o como adjunto.
        var origen: String? = nil
        var tipo: String? = nil
        var subtipo: String? = nil
        var titulo: String? = nil
        var creado: Date? = nil
        /// Conversación y agente de origen, para poder volver al hilo desde la lista.
        var sessionID: String? = nil
        var agentID: String? = nil
        /// La key del objeto en el bucket cuando es una descarga de video registrada. Viene
        /// dentro de la URL de 7 días del ```eb-file```, así que es lo que deja reconocer que
        /// la tarjeta vieja y la del servidor son el MISMO archivo.
        var objectKey: String? = nil
        /// Una descarga/montaje de video (`VideoRun`): el agente la entrega SIEMPRE en el texto
        /// del hilo (```eb-file```), así que no se cose al final.
        var videoRunID: String? = nil
        /// La página publicada de un index de sitio (`liveUrl`). Ver `Delivery.liveURL`.
        var liveURL: String? = nil
        /// Tras qué mensaje del historial va (índice del servidor; -1 = arriba). `nil` = gs no
        /// lo sabe (hilo sin horas, gs viejo) y se cose al final como antes.
        var despuesDe: Int? = nil
    }

    /// Baja un archivo de la cuenta.
    ///
    /// ⚠️ Refresca la firma SIEMPRE antes de bajar. La URL que viajó en el prompt caduca a
    /// las 6 h, y una descarga que falla por firma vencida se ve exactamente igual que un
    /// audio corrupto: mismo silencio, causa distinta.
    ///
    /// Lo ya bajado sale de `ArchivosEnDisco` (por id, no por URL: la firma cambia y el
    /// contenido no) sin tocar la red; lo nuevo se guarda ahí al llegar.
    static func bajar(_ id: String, guardar: Bool = true) async throws -> Data {
        if let d = await ArchivosEnDisco.leer(id) { return d }
        let url = try await urlDe(id)
        guard let u = URL(string: url) else { throw Fallo.mensaje("Ese archivo ya no está.") }
        var req = URLRequest(url: u)
        req.assumesHTTP3Capable = false
        let (datos, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, !datos.isEmpty else {
            throw Fallo.mensaje("No pude bajar el archivo.")
        }
        if guardar { ArchivosEnDisco.guardar(datos, id: id) }
        return datos
    }

    /// La misma liga del almacenamiento, recién firmada (`GET /api/v2/me/files/fresh?u=`).
    /// `nil` si no es nuestra o ya no es de esta cuenta: quien llama se queda con la original.
    static func urlFresca(_ original: URL) async throws -> URL? {
        // ⚠️ A mano y no con `queryItems`: ése deja `&` y `=` sin codificar y la URL firmada
        // (llena de `&X-Amz-…=`) llegaría partida.
        var permitidos = CharacterSet.alphanumerics
        permitidos.insert(charactersIn: "-._~")
        guard let u = original.absoluteString.addingPercentEncoding(withAllowedCharacters: permitidos),
              let pedir = URL(string: Session.base.appendingPathComponent("api/v2/me/files/fresh").absoluteString + "?u=" + u)
        else { return nil }
        var req = URLRequest(url: pedir)
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        let (datos, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let s = j["url"] as? String
        else { return nil }
        return URL(string: s)
    }

    /// Una firma nueva para un archivo que ya está subido.
    static func urlDe(_ id: String) async throws -> String {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/files/\(id)"))
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        let (datos, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let url = j["url"] as? String
        else { throw Fallo.mensaje("Ese archivo ya no está.") }
        return url
    }

    /// Borra un archivo de la cuenta. Molde de `desconectar(_:)`.
    ///
    /// ⚠️ Devuelve `.sinSoporte` si el servidor no conoce el endpoint (404/405/501), y eso
    /// **no es lo mismo que un fallo**: quien llama NO debe quitar la fila de la lista. Si
    /// la quitara, el objeto seguiría en el almacenamiento sin nada que lo nombre — el
    /// huérfano que este borrado viene justo a evitar.
    enum Borrado: Equatable { case hecho, sinSoporte, fallo(String) }

    static func borrarArchivo(_ id: String) async -> Borrado {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/files/\(id)"))
        req.httpMethod = "DELETE"
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return .fallo("No pude identificarte.") }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        guard let (datos, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse
        else { return .fallo("No hay conexión.") }

        switch http.statusCode {
        case 200, 202, 204: return .hecho
        // Ya no está: para quien mira la lista, borrado es borrado.
        case 404 where !(String(decoding: datos, as: UTF8.self).contains("Cannot DELETE")):
            return .hecho
        case 404, 405, 501: return .sinSoporte
        default:
            let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
            return .fallo((j?["error"] as? String) ?? "El servidor contestó \(http.statusCode).")
        }
    }

    /// Apunta este teléfono para que el servidor pueda avisarte con la app cerrada.
    ///
    /// ⚠️ Es lo único que hace que «tu agente terminó» llegue cuando no estás mirando: iOS
    /// suspende la app a los pocos segundos de irte y con ella muere el socket. Sin esto,
    /// los avisos sólo existen mientras la app vive — justo cuando menos falta hacen.
    ///
    /// Si el servidor todavía no conoce el endpoint, se dice en la bitácora y no se rompe
    /// nada: la app queda lista para el día que lo tenga.
    /// `true` si gs lo guardó.
    @discardableResult
    static func registrarDispositivo(token: String, entorno: String) async -> Bool {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/devices"))
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = false
        guard let bearer = try? await Session.accessToken() else { return false }
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "token": token, "plataforma": "ios", "entorno": entorno,
        ])
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else {
            EasyBitsClient.diag("[push] no pude registrar el teléfono: sin conexión")
            return false
        }
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch codigo {
        case 200, 201, 204: EasyBitsClient.diag("[push] teléfono registrado")
        case 404, 405, 501: EasyBitsClient.diag("[push] gs todavía no sabe registrar teléfonos")
        default:            EasyBitsClient.diag("[push] el registro contestó \(codigo)")
        }
        return (200..<300).contains(codigo)
    }

    /// Quita este teléfono de la cuenta con la que se está saliendo. Best-effort: sin red,
    /// cerrar sesión tiene que funcionar igual (el siguiente registro pisa al dueño).
    static func unregisterDevice(token: String) async {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/devices"))
        req.httpMethod = "DELETE"
        req.assumesHTTP3Capable = false
        req.timeoutInterval = 10
        guard let bearer = try? await Session.accessToken() else { return }
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["token": token])
        let status = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        EasyBitsClient.diag("[push] teléfono dado de baja (\(status))")
    }

    /// Los archivos que se subieron en una conversación.
    ///
    /// Es lo que deja RECONSTRUIR un adjunto al recargar un hilo: el replay de ACP devuelve
    /// sólo texto, así que sin esto una nota de voz vuelve como una línea muerta. Se cruza
    /// por NOMBRE, que dentro de una sesión es único (los de voz llevan marca de tiempo).
    ///
    /// Sin red contesta con la última lista guardada de esa conversación: sin ella, un hilo
    /// abierto sin conexión perdía sus adjuntos aunque ya se hubieran visto.
    ///
    /// ⚠️ Con el AGENTE: los ids de sesión (`20260930_1`) se repiten entre agentes y, sólo con
    /// la sesión, un hilo enseñaba los archivos del homónimo de otro agente (2026-09-30).
    static func archivosDe(sesion: String, agente: String) async -> [String: ArchivoDeSesion] {
        let q = [URLQueryItem(name: "sesion", value: sesion), URLQueryItem(name: "agente", value: agente)]
        return mapaDeSesion(await accountFiles(query: q) ?? guardados(query: q) ?? [])
    }

    /// Los archivos de una conversación que llegaron DENTRO del historial (`?archivos=1`):
    /// mismo shape que `/me/files`; se guardan en disco igual, para abrir sin red. `nil` = no
    /// se pudieron leer.
    static func archivosDe(sesion: String, agente: String, datos: Data) -> [String: ArchivoDeSesion]? {
        guard let lista = parsearArchivos(datos) else { return nil }
        let q = [URLQueryItem(name: "sesion", value: sesion), URLQueryItem(name: "agente", value: agente)]
        ListasDeArchivosEnDisco.guardar(datos, clave: claveDeLista(q))
        return mapaDeSesion(lista)
    }

    /// La última lista de una conversación que se guardó en disco, sin red. `nil` = nunca
    /// se guardó.
    static func archivosGuardadosDe(sesion: String, agente: String) -> [String: ArchivoDeSesion]? {
        guardados(query: [URLQueryItem(name: "sesion", value: sesion), URLQueryItem(name: "agente", value: agente)]).map(mapaDeSesion)
    }

    private static func mapaDeSesion(_ lista: [ArchivoDeSesion]) -> [String: ArchivoDeSesion] {
        var mapa: [String: ArchivoDeSesion] = [:]
        for a in lista {
            // ⚠️ Una entrega del agente puede repetir nombre (dos «informe.pdf»): la clave
            // lleva el id para no perder ninguna. Los adjuntos de la persona siguen por nombre.
            mapa[a.origen == "agente" ? "\(a.nombre)#\(a.id)" : a.nombre] = a
        }
        return mapa
    }

    /// TODOS los archivos de la cuenta (lo subido, lo entregado y las descargas de video),
    /// de cualquier conversación y cualquier app. `nil` = no se pudo preguntar, que no es
    /// lo mismo que una cuenta vacía.
    static func accountFiles(kind: String? = nil) async -> [ArchivoDeSesion]? {
        await accountFiles(query: kind.map { [URLQueryItem(name: "kind", value: $0)] } ?? [])
    }

    /// La última biblioteca de la cuenta guardada en disco, para el primer pintado.
    static func accountFilesGuardados(kind: String? = nil) -> [ArchivoDeSesion]? {
        guardados(query: kind.map { [URLQueryItem(name: "kind", value: $0)] } ?? [])
    }

    /// La llave en disco de una consulta a `/me/files`: `cuenta`, `cuenta-kind-video`,
    /// `sesion-<id>`. Sin nada de la cuenta: al cerrar sesión se borra todo.
    private static func claveDeLista(_ query: [URLQueryItem]) -> String {
        guard !query.isEmpty else { return "cuenta" }
        return query.map { q in
            (q.name == "sesion" ? "sesion" : "cuenta-\(q.name)") + "-" + (q.value ?? "")
        }.joined(separator: "_")
    }

    private static func guardados(query: [URLQueryItem]) -> [ArchivoDeSesion]? {
        ListasDeArchivosEnDisco.leer(clave: claveDeLista(query)).flatMap(parsearArchivos)
    }

    /// `createdAt` llega con milisegundos (`toISOString`), y el `ISO8601DateFormatter` por
    /// defecto NO los acepta: devolvía `nil` y todas las entregas caían sin fecha.
    private static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }

    private static func accountFiles(query: [URLQueryItem]) async -> [ArchivoDeSesion]? {
        var comp = URLComponents(url: Session.base.appendingPathComponent("api/v2/me/files"),
                                 resolvingAgainstBaseURL: false)
        if !query.isEmpty { comp?.queryItems = query }
        guard let url = comp?.url, let token = try? await Session.accessToken() else { return nil }
        var req = URLRequest(url: url)
        req.assumesHTTP3Capable = false
        // El hilo espera a esta lista antes de pintarse: con los 60 s por defecto, una
        // conexión muerta tras dormir retenía la conversación entera.
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (datos, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let result = parsearArchivos(datos)
        else { return nil }
        ListasDeArchivosEnDisco.guardar(datos, clave: claveDeLista(query))
        return result
    }

    static func parsearArchivos(_ datos: Data) -> [ArchivoDeSesion]? {
        guard let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let lista = j["files"] as? [[String: Any]]
        else { return nil }

        var result: [ArchivoDeSesion] = []
        for f in lista {
            guard let id = f["id"] as? String, let nombre = f["name"] as? String else { continue }
            // ⚠️ El `meta` puede no estar: los archivos anteriores a que se guardara nacieron
            // sin él. Sin duración no hay reproductor, y así es como debe ser — inventarle
            // una onda plana sería pintar un widget que miente sobre lo que se grabó.
            var segundos: Double?
            var onda: [Float]?
            var meta: [String: Any] = [:]
            if let crudo = f["meta"] as? String,
               let m = try? JSONSerialization.jsonObject(with: Data(crudo.utf8)) as? [String: Any] {
                meta = m
                segundos = m["segundos"] as? Double
                if let b64 = m["onda"] as? String, let bytes = Data(base64Encoded: b64) {
                    onda = bytes.map { Float($0) / 255 }
                }
            }
            var a = ArchivoDeSesion(id: id, nombre: nombre,
                                    mime: (f["mime"] as? String) ?? "application/octet-stream",
                                    bytes: (f["size"] as? Int) ?? 0,
                                    segundos: segundos, onda: onda)
            a.origen = meta["origen"] as? String
            a.tipo = meta["tipo"] as? String
            a.subtipo = meta["subtipo"] as? String
            a.titulo = meta["titulo"] as? String
            a.agentID = meta["agentId"] as? String
            a.objectKey = meta["objectKey"] as? String
            a.videoRunID = meta["videoRunId"] as? String
            a.liveURL = (f["liveUrl"] as? String) ?? (meta["liveUrl"] as? String)
            a.sessionID = f["sessionId"] as? String
            a.creado = parseDate(f["createdAt"] as? String)
            a.despuesDe = f["afterIndex"] as? Int
            result.append(a)
        }
        return result
    }

    /// El plan personal, su uso y si le aplica a `agentId`. nil = sin red o gs viejo.
    static func usage(agentId: String) async -> PersonalUsage? {
        var comps = URLComponents(url: Session.base.appendingPathComponent("api/v2/me/usage"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "agente", value: agentId)]
        var req = URLRequest(url: comps.url!)
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return nil }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let uso = PersonalUsage.decode(data)
        if uso != nil { UsoEnDisco.guardar(data, agente: agentId) }
        return uso
    }

    /// Sube la foto de perfil (`PUT /api/v2/me/avatar`, JPEG, máx. 5 MB). gs la recorta a
    /// 512 y contesta `{avatarUrl}` (firmada, 6 h).
    static func subirAvatar(_ jpeg: Data) async throws -> URL? {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/avatar"))
        req.httpMethod = "PUT"
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 60
        let (datos, resp) = try await URLSession.shared.upload(for: req, from: jpeg)
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
        guard codigo == 200 else { throw Fallo.mensaje((j?["error"] as? String) ?? "No pude subir la foto (\(codigo)).") }
        return (j?["avatarUrl"] as? String).flatMap(URL.init(string:))
    }

    static func borrarAvatar() async throws {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/avatar"))
        req.httpMethod = "DELETE"
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: req)
    }

    /// Lo que gs sabe de la persona (`GET /api/v2/me`): su foto y su nombre. `nil` si falla.
    struct Me: Sendable {
        let avatarURL: URL?
        let name: String?
    }

    static func me() async -> Me? {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me"))
        req.assumesHTTP3Capable = false
        guard let token = try? await Session.accessToken() else { return nil }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (datos, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any] else { return nil }
        let name = (j["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Me(avatarURL: (j["avatarUrl"] as? String).flatMap(URL.init(string:)),
                  name: name?.isEmpty == false ? name : nil)
    }

    /// La foto del servidor (`GET /api/v2/me` → `avatarUrl`). `nil` si no hay o falla.
    static func avatarURL() async -> URL? { await me()?.avatarURL }

    /// Cambia el nombre (`PATCH /api/v2/me {name}`, 1–60). Devuelve el nombre que quedó o el
    /// motivo del fallo; un 400 trae `error` (y `detalle`) de gs.
    static func cambiarNombre(_ nombre: String) async -> Result<String, MensajeDeFallo> {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me"))
        req.httpMethod = "PATCH"
        req.assumesHTTP3Capable = false
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let token = try? await Session.accessToken() else { return .failure(.init("Tu sesión expiró. Vuelve a entrar.")) }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": nombre])
        guard let (datos, resp) = try? await URLSession.shared.data(for: req) else {
            return .failure(.init("Sin conexión. Inténtalo de nuevo."))
        }
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any]
        if codigo == 200 { return .success((j?["name"] as? String) ?? nombre) }
        if codigo == 400, let e = (j?["detalle"] as? String) ?? (j?["error"] as? String) {
            return .failure(.init(e))
        }
        return .failure(.init("No pude guardar tu nombre (\(codigo)). Inténtalo más tarde."))
    }

    /// Un motivo legible para enseñar tal cual.
    struct MensajeDeFallo: Error, Sendable {
        let texto: String
        init(_ texto: String) { self.texto = texto }
    }

    /// Cuánto almacenamiento lleva usado la cuenta.
    static func almacenamiento() async throws -> Almacenamiento? {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/files"))
        req.assumesHTTP3Capable = false
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        let (datos, _) = try await URLSession.shared.data(for: req)
        guard let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let s = j["storage"] as? [String: Any] else { return nil }
        return Almacenamiento(usados: (s["usedBytes"] as? Int) ?? 0,
                              tope: (s["limitBytes"] as? Int) ?? 0,
                              tier: (s["tier"] as? String) ?? "")
    }

    /// Los agentes de la cuenta. Si está vacía, el servidor le provisiona el primero.
    static func flota() async throws -> Flota {
        var req = URLRequest(url: Session.base.appendingPathComponent("api/v2/me/agents"))
        req.setValue("Bearer \(try await Session.accessToken())", forHTTPHeaderField: "Authorization")
        // Igual que en EasyBitsClient: HTTP/3 mata las respuestas largas en silencio.
        req.assumesHTTP3Capable = false

        let (datos, resp) = try await URLSession.shared.data(for: req)
        let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // Un 401 aquí significa que el token murió entre el refresco y esta petición
        // (revocado desde otro sitio, por ejemplo). Se cierra la sesión para que la app
        // vuelva al login en vez de quedarse en un error que no se arregla solo.
        if codigo == 401 { Session.cerrar(); throw Session.Fallo.caducada }
        guard codigo == 200 else { throw Fallo.servidor(codigo) }

        guard let j = try? JSONSerialization.jsonObject(with: datos) as? [String: Any],
              let lista = j["agentes"] as? [[String: Any]]
        else { throw URLError(.cannotParseResponse) }

        var cuentas: [AgentAccount] = []
        var faltan = false

        for a in lista {
            guard let id = a["id"] as? String else { continue }
            let nombre = (a["nombre"] as? String) ?? "Ghosty"
            let cx = a["conexion"] as? [String: Any]
            let tipo = cx?["tipo"] as? String
            let token = cx?["token"] as? String
            // ⚠️ Se siguen exigiendo, aunque con gs el que conoce a la caja sea el
            // servidor. Los quité «porque ya no hacen falta» y la flota pasó de un agente
            // a CATORCE: aparecieron todos los de la cuenta —agentes de otros motores,
            // restos de pruebas— y la app dejó a la persona hablando con uno que no era el
            // suyo. Que un agente tenga caja ACP es lo que lo hace suyo aquí.
            //
            // La excepción es el gancho de desarrollo, que ya dice a cuál quiere hablarle.
            let pedidoAMano = Gancho.valor("GHOSTY_SOLO_AGENTE")
            // Un agente de gs se lista AUNQUE no traiga token: la app habla con él por
            // gs (HTTP), no por el WebSocket de la caja, y desde el 2026-09-16 eso vale
            // para cualquier motor. Lo que antes desbordaba la lista (14 agentes) hoy se
            // ordena por último uso y favoritos. Los de EasyBits siguen exigiendo token.
            let origenGS = (a["origen"] as? String) == "gs"
            if token == nil, pedidoAMano != id, !origenGS {
                // Sin material de conexión no se puede conversar con él. Se cuenta para
                // poder decirlo, y no se mete a la lista: un agente en pantalla que no
                // contesta es peor que uno que no aparece.
                if a["necesitaToken"] != nil { faltan = true }
                continue
            }
            if token == nil, a["necesitaToken"] != nil { faltan = true }
            let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let iso2 = ISO8601DateFormatter()
            let ultima = (a["ultimaActividad"] as? String).flatMap { iso.date(from: $0) ?? iso2.date(from: $0) }
            cuentas.append(AgentAccount(
                id: id,
                token: token ?? "",
                name: nombre,
                // El host lo manda el servidor: cablearlo aquí ataría la app a UN
                // dominio de cajas, y ya hay dos fierros.
                host: tipo == "acp" ? cx?["host"] as? String : nil,
                motor: a["motor"] as? String,
                compartidoPor: a["compartidoPor"] as? String,
                ultimaActividad: ultima,
                space: AgentSpace(json: a["espacio"] as? [String: Any]),
                model: a["modelo"] as? String,
                tono: a["tono"] as? String,
                color: a["color"] as? String,
                nativeSubagents: a["subagentesNativos"] as? Bool
            ))
        }

        let enrol = j["enrolamiento"] as? [String: Any]
        let creado = (enrol?["creado"] as? Bool) ?? false
        var motivo: String?
        if !creado, cuentas.isEmpty {
            switch enrol?["motivo"] as? String {
            case "sin-cupo": motivo = "Ahora mismo no podemos crear tu agente. Inténtalo en un rato."
            case "error":    motivo = "No pudimos crear tu agente. Inténtalo de nuevo."
            default:         motivo = nil   // "ya-tenia" con lista vacía: ver `faltan`
            }
        }

        let usuario = j["usuario"] as? [String: Any]
        return Flota(correo: usuario?["email"] as? String,
                     agentes: cuentas, faltanTokens: faltan, motivoSinAgente: motivo)
    }
}
