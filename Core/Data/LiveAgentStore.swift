import Foundation
// SwiftUI sólo por `withAnimation`: la entrega se inserta animada y la transacción
// tiene que envolver al append (ver el comentario de abajo).
import SwiftUI
import Observation

/// El store real: habla con las cajas de EasyBits. Implementa el mismo protocolo que
/// el mock, así que las vistas no cambian al pasar de uno a otro.
@Observable
@MainActor
final class LiveAgentStore: AgentStoring {

    var agents: [Agent] = []
    var selectedAgentID: Agent.ID = ""
    var log: [LogEntry] = []
    var permissionHistory: [PermissionRecord] = []
    var artifacts: [Artifact] = []
    var deliveredToday: [Artifact] = []

    enum Conexion: Equatable {
        case cargando, lista, sinLlave
        case fallo(String)
    }
    var conexion: Conexion = .cargando
    var ultimoUso: (entrada: Int, salida: Int)?

    /// Un canal por agente: su socket, su hilo y su turno. Cambiar de agente cambia
    /// de canal, no cancela nada. Ver `AgentChannel.swift`.
    private(set) var channels: [String: AgentChannel] = [:]

    /// Puertas para el modo demo. `cuentas` y `channels` son privados a propósito —nadie de
    /// fuera debe montarlos— y la demo vive en otro archivo.
    func ponerCanalesDeDemo(_ nuevos: [String: AgentChannel]) { channels = nuevos }
    func ponerCuentasDeDemo(_ nuevas: [AgentAccount]) { cuentas = nuevas }
    private var cuentas: [AgentAccount] = []
    /// Sync v2: el stream de la cuenta y lo que cada aviso tiene pendiente de pedir.
    let accountEvents = AccountEvents()
    private var accountRefresh: [String: Task<Void, Never>] = [:]

    /// Lo que gs dijo de los subagentes de un agente (`subagentesNativos`); `nil` = no lo dijo.
    func nativeSubagents(of agentID: String) -> Bool? {
        cuentas.first(where: { $0.id == agentID })?.nativeSubagents
    }

    /// 👍/👎 por turno, ya pintado aunque gs no lo tenga aún (ver `FeedbackLedger`).
    /// En demo sólo vive en memoria: ni red ni base, y cada recorrido arranca sin votos.
    var feedback: [String: Feedback] = DemoData.encendido ? [:]
        : Dictionary(FeedbackLedger.all().map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    /// Los votos que van de camino, para no mandar dos veces el mismo.
    @ObservationIgnored fileprivate var sendingFeedback: Set<String> = []

    var canalActivo: AgentChannel? { channels[selectedAgentID] }
    /// La conversación que se está mirando.
    var hiloActivo: ChatThread? { canalActivo?.hilo }

    /// Todas las conversaciones que están contestando o esperándote, de todos los agentes.
    /// Es lo que pinta la fila de chips y lo que decide el punto de la pestaña.
    var enCurso: [(canal: AgentChannel, hilo: ChatThread)] {
        agents.compactMap { channels[$0.id] }.flatMap { c in
            c.threads.filter { $0.trabajando || $0.pendingPermission != nil }.map { (c, $0) }
        }
    }

    /// Agentes con algo que no has visto: terminaron o piden permiso mientras mirabas
    /// otra cosa. Es lo que enciende el punto de la pestaña Flota.
    private(set) var sinVer: Set<String> = []

    var hayPendientes: Bool { !sinVer.isEmpty }

    /// Pedirle al chat que abra el teclado al llegar. Lo enciende quien te manda allí
    /// —el botón de nueva conversación— y lo apaga el chat al obedecer.
    var pedirTeclado = false
    /// Un límite del plan frenó el último envío: la conversación lo enseña en una hoja nativa.
    var limitNotice: String?

    func visto(_ id: String) { sinVer.remove(id) }
    func vistoTodo() { sinVer.removeAll() }

    /// Los que están trabajando ahora mismo, en el orden de la flota. Es lo que pinta
    /// la barra de "trabajando en segundo plano".
    var trabajando: [AgentChannel] { agents.compactMap { channels[$0.id] }.filter(\.trabajando) }

    /// Cuántos turnos puede tener UN agente a la vez.
    ///
    /// ⚠️ Es un tope NUESTRO, no uno que diga la caja: no hay número documentado, y
    /// preferimos decirlo nosotros a que la caja falle de una forma que no sabemos leer.
    /// Tres es también el techo humano: más de tres cosas a la vez no las sigues en una
    /// pantalla de teléfono.
    static let topeDeTurnos = 3

    // MARK: - Fachada del canal activo
    //
    // Las vistas siguen hablando de "la conversación" y "el turno" en singular: lo que
    // cambió es que ahora eso es SIEMPRE el canal seleccionado, no un estado global.

    var messages: [Message] {
        get { hiloActivo?.mensajes ?? [] }
        set { hiloActivo?.mensajes = newValue }
    }
    var currentTurn: TurnActivity? {
        get { hiloActivo?.turno }
        set { hiloActivo?.turno = newValue }
    }
    /// Tu mensaje clavado arriba del hilo que estás mirando. Ver `ChatThread.anclaArriba`.
    var anclaDelHilo: String? {
        get { hiloActivo?.anclaArriba }
        set { hiloActivo?.anclaArriba = newValue }
    }
    /// El permiso que hay que contestar. Si el que miras no tiene, se enseña el de
    /// CUALQUIER hilo de este agente: un turno detenido esperándote no puede quedar
    /// escondido detrás de la conversación que resulte estar abierta.
    var pendingPermission: PermissionRequest? {
        get { hiloActivo?.pendingPermission ?? canalActivo?.esperandoPermiso.first?.pendingPermission }
        set { hiloActivo?.pendingPermission = newValue }
    }
    /// El permiso de la conversación ABIERTA y nada más: la tarjeta del chat. Enseñar el de
    /// otra conversación ahí la pegaba en todas; ésas se ven en la lista («Espera tu visto
    /// bueno») y llegan por push.
    var threadPermission: PermissionRequest? { hiloActivo?.pendingPermission }
    var remoteSessions: [ACPClient.Session] {
        get { canalActivo?.remoteSessions ?? [] }
        set { canalActivo?.remoteSessions = newValue }
    }
    var estadoHilos: EstadoHilos {
        get { canalActivo?.estadoHilos ?? .sinPedir }
        set { canalActivo?.estadoHilos = newValue }
    }
    var infoDeLaCaja: String? { canalActivo?.infoDeLaCaja }
    var hiloAbierto: String? { hiloActivo?.sesionID }
    var despertando: Bool { canalActivo?.despertando ?? false }
    /// La identidad de la conversación que se mira. La usa la vista para saber cuándo
    /// tiene que volver a poner el ojo abajo. ⚠️ Es la LOCAL: dos conversaciones nuevas
    /// del mismo agente no tienen `sesionID` todavía y serían indistinguibles.
    var claveDelHilo: String { hiloActivo?.clave ?? "" }
    let bitacora = TurnLogStore()
    /// Las conversaciones guardadas en el teléfono. Ver `CacheDeHilos.swift`.
    /// El único store de la app.
    ///
    /// ⚠️ Existe porque un push llega al **delegado**, que no tiene vista ni entorno de
    /// SwiftUI: sin un punto de entrada como éste, despertar en el fondo para recoger una
    /// respuesta no tiene a quién pedírselo. Nace aquí y `RootView` usa ÉSTE, no otro.
    static let compartido = LiveAgentStore()

    let cache = CacheDeHilos()

    /// Las vistas previas de «Chats» de las conversaciones que NO están abiertas en
    /// memoria, por `agente/sesión`. Las abiertas se leen en vivo de su hilo.
    private(set) var vistasPrevias: [String: ChatPreview] = [:]
    /// Conversaciones que se están archivando: se esconden YA (optimista) y vuelven si
    /// gs no pudo. Llave `agente/sesión`.
    private(set) var archivando: Set<String> = []
    private var precargando = false
    private var ultimaPrecarga: Date?
    /// `VistoHasta` vive en UserDefaults, que SwiftUI no observa: esto cambia cada vez que se
    /// marca algo como leído para que la lista se repinte.
    private(set) var marcasDeLectura = 0

    /// Algo se marcó como leído por fuera (la selección de «Chats»): repintar.
    func marcarLeidas() { marcasDeLectura += 1 }

    /// «Leer todo» del menú de «Chats»: todo lo que contestó queda como visto.
    func leerTodo() {
        for (agente, canal) in channels {
            for h in canal.threads {
                h.visto = true
                if let sid = h.sesionID { VistoHasta.marcar(agente, sid) }
            }
            for s in canal.remoteSessions { VistoHasta.marcar(agente, s.id) }
        }
        sinVer.removeAll()
        marcasDeLectura += 1
    }

    /// Cuántas conversaciones de TODOS los agentes contestaron algo que no has visto. Es el
    /// número junto a la flecha de atrás del hilo, como el de WhatsApp.
    var unreadChats: Int {
        var n = 0
        for (agente, canal) in channels {
            let abiertas = Set(canal.threads.compactMap(\.sesionID))
            n += canal.threads.filter { $0.termino != nil && !$0.visto && $0.clave != hiloActivo?.clave }.count
            n += canal.remoteSessions.filter { !abiertas.contains($0.id) && isUnread($0, agent: agente) }.count
        }
        return n
    }

    /// Lo que se pinta de una conversación en «Chats».
    func preview(_ agente: String, _ sesion: String?) -> ChatPreview? {
        guard let sesion else { return nil }
        if let h = channels[agente]?.hilo(sesion: sesion), !h.mensajes.isEmpty { return ChatPreview.de(h.mensajes) }
        return vistasPrevias["\(agente)/\(sesion)"]
    }

    /// ¿Contestó algo que no has visto? La misma regla que el punto: su último turno
    /// terminó después de la última vez que la miraste.
    func isUnread(_ s: ACPClient.Session, agent agente: String) -> Bool {
        _ = marcasDeLectura
        guard let u = s.lastTurn, !u.isAlive, u.estado == "done", let fin = u.finishedAt else { return false }
        return fin > (VistoHasta.de(agente, s.id) ?? .distantPast)
    }

    /// Rehace las vistas previas desde lo guardado en el teléfono. Barato: no toca la red.
    func recalcularVistasPrevias() {
        var nuevas: [String: ChatPreview] = [:]
        for (agente, canal) in channels {
            for s in canal.remoteSessions {
                guard let m = cache.abierto(agente, sesion: s.id), let v = ChatPreview.de(m) else { continue }
                nuevas["\(agente)/\(s.id)"] = v
            }
        }
        if nuevas != vistasPrevias { vistasPrevias = nuevas }
    }

    /// Como WhatsApp: al entrar a «Chats» se bajan en segundo plano, de 4 en 4, los hilos
    /// sin leer y los 20 más recientes que no estén guardados. Así abrir cualquiera pinta
    /// al instante y la lista tiene de qué sacar su renglón gris.
    ///
    /// ⚠️ Con freno de 20 s: entrar y salir de la lista no es una ronda de descargas.
    func precargarChats() async {
        guard !DemoData.encendido, Session.haySesion, !precargando else { return }
        if let u = ultimaPrecarga, Date().timeIntervalSince(u) < 20 { return }
        precargando = true
        ultimaPrecarga = Date()
        defer { precargando = false }
        // Lo que miras y la lista de cada agente van antes que las vistas previas.
        await fleetRound?.value
        recalcularVistasPrevias()

        var todas: [(canal: AgentChannel, sesion: ACPClient.Session, isUnread: Bool)] = []
        for canal in channels.values {
            for s in canal.remoteSessions {
                // Lo que está abierto en memoria ya se ve en vivo: no hay que bajarlo.
                if let h = canal.hilo(sesion: s.id), !h.mensajes.isEmpty { continue }
                todas.append((canal, s, isUnread(s, agent: canal.cuenta.id)))
            }
        }
        todas.sort { ($0.sesion.updatedAt ?? .distantPast) > ($1.sesion.updatedAt ?? .distantPast) }
        var elegidas = todas.filter(\.isUnread)
        for t in todas.prefix(20) where !t.isUnread && cache.abierto(t.canal.cuenta.id, sesion: t.sesion.id) == nil {
            elegidas.append(t)
        }
        elegidas = Array(elegidas.prefix(24))
        guard !elegidas.isEmpty else { return }
        EasyBitsClient.diag("[chats] precargo \(elegidas.count) conversaciones")
        for inicio in stride(from: 0, to: elegidas.count, by: 4) {
            let tanda = elegidas[inicio..<min(inicio + 4, elegidas.count)]
            await withTaskGroup(of: Void.self) { g in
                for t in tanda {
                    let canal = t.canal, s = t.sesion
                    g.addTask { await self.precargar(s, de: canal) }
                }
            }
        }
    }

    private func precargar(_ s: ACPClient.Session, de canal: AgentChannel, force: Bool = false) async {
        let agente = canal.cuenta.id
        let llave = "\(agente)|\(s.id)"
        guard !trayendo.contains(llave) else { return }
        trayendo.insert(llave)
        defer { trayendo.remove(llave) }
        do {
            let cliente = try await asegurarSocket(canal)
            guard let replay = try await cliente.cargar(s.id, cwd: s.cwd) else { return }
            let mensajes = ReplayToMessages.convertir(replay)
            guard !mensajes.isEmpty else { return }
            // Si mientras bajaba la abriste, manda el hilo abierto: no se toca.
            if let h = canal.hilo(sesion: s.id), !h.mensajes.isEmpty, !force { return }
            cache.guardarUno(agente, sesion: s.id, mensajes: mensajes)
            vistasPrevias["\(agente)/\(s.id)"] = ChatPreview.de(mensajes)
        } catch {
            EasyBitsClient.diag("[chats] no pude precargar \(s.id): \(error)")
        }
    }

    /// Abre una conversación desde «Chats» AL INSTANTE: se pinta lo guardado y el hilo
    /// del servidor lo sustituye cuando llegue. Antes se esperaba a la red para navegar.
    func openFromChats(agent agente: String, session s: ACPClient.Session) {
        if agente != selectedAgentID { seleccionar(agente) }
        guard let canal = channels[agente] else { return }
        VistoHasta.marcar(agente, s.id)
        marcasDeLectura += 1
        if let ya = canal.hilo(sesion: s.id) {
            focus(ya, agent: agente)
            if ya.trabajando { return }
        } else {
            let h = canal.abrir(s.id)
            if let guardado = cache.abierto(agente, sesion: s.id) { h.mensajes = guardado }
            h.visto = true
        }
        sinVer.remove(agente)
        Task { await abrirHilo(s) }
    }

    /// Archiva (borra de tu agente) una conversación, optimista: desaparece de la lista
    /// YA y vuelve si gs no pudo. Es el «Archivar» de Android.
    func archivar(agente: String, sesion: String?, hilo: ChatThread? = nil) {
        guard let canal = channels[agente] else { return }
        let llave = "\(agente)/\(sesion ?? hilo?.clave ?? "")"
        withAnimation(Self.alBorrar) { _ = archivando.insert(llave) }
        Task {
            if let hilo {
                await borrarConversacion(hilo)
            } else if let sesion, let s = canal.remoteSessions.first(where: { $0.id == sesion }) {
                await borrarGuardada(s, de: agente)
            }
            // Si sigue en la lista es que no se pudo: vuelve, y `falloAlBorrar` lo dice.
            withAnimation(Self.alBorrar) { _ = archivando.remove(llave) }
            if let sesion { vistasPrevias["\(agente)/\(sesion)"] = nil }
        }
    }

    /// Lo que el agente ha entregado por este teléfono. Ver `Deliveries.swift`.
    let deliveries = DeliveryStore()

    /// ¿Se cayó el último envío ANTES de llegar al agente?
    ///
    /// Sólo lo enciende un fallo de subida, no un turno que reventó a medias: el
    /// compositor lo usa para devolverle sus adjuntos a la persona, y devolvérselos
    /// después de que el agente ya los recibió sería duplicarlos.
    /// ⚠️ Ahora sale del HILO. Global, con dos envíos a la vez, el fallo de uno le
    /// devolvía los adjuntos a la conversación equivocada — o le borraba los suyos a la
    /// que sí salió.
    var ultimoEnvioFallo: Bool { hiloActivo?.envioFallo ?? false }

    /// Lo que dijo el servidor si un adjunto no se pudo subir. El compositor lo enseña.
    var falloDeSubida: String?

    /// Cuánto almacenamiento lleva usado la cuenta. Lo dice el SERVIDOR.
    private(set) var almacenamiento: GhostyAPI.Almacenamiento?

    /// Las integraciones de la cuenta. Vacío = no hay ninguna; `hayConectores` false =
    /// el servidor todavía no lo soporta, y entonces la entrada NO se enseña.
    private(set) var conectores: [Conector] = []
    private(set) var hayConectores = false

    /// Lo que existe hoy en el registry de Teams. Se enseña DESACTIVADO mientras el
    /// servidor no lo sirva: la lista se irá completando conforme cada uno se active desde
    /// el teléfono, y verla es más útil que una pantalla vacía.
    ///
    /// ⚠️ Es un respaldo para pintar, NO una promesa de que funcionan: cada fila dice "muy
    /// pronto" y no se puede tocar. En cuanto el servidor conteste, manda él.
    private static let catalogo: [Conector] = [
        // Las de casa primero: son las que de verdad vamos a activar antes, y las que
        // reconoces por su marca sin leer el nombre.
        Conector(id: "easybits", nombre: "EasyBits", conectado: false, disponible: false),
        Conector(id: "denik", nombre: "Deník", conectado: false, disponible: false),
        Conector(id: "mailmask", nombre: "Mailmask", conectado: false, disponible: false),
        Conector(id: "github", nombre: "GitHub", conectado: false, disponible: false),
        Conector(id: "google", nombre: "Gmail", conectado: false, disponible: false),
        Conector(id: "google-calendar", nombre: "Google Calendar", conectado: false, disponible: false),
        Conector(id: "google-drive", nombre: "Google Drive", conectado: false, disponible: false),
        Conector(id: "calendly", nombre: "Calendly", conectado: false, disponible: false),
        Conector(id: "spotify", nombre: "Spotify", conectado: false, disponible: false),
        Conector(id: "canva", nombre: "Canva", conectado: false, disponible: false),
        Conector(id: "odoo", nombre: "Odoo", conectado: false, disponible: false),
        Conector(id: "kommo", nombre: "Kommo", conectado: false, disponible: false),
        // Los de llave (4-oct), para que el respaldo coincida con la web.
        Conector(id: "stripe", nombre: "Stripe", conectado: false, disponible: false),
        Conector(id: "notion", nombre: "Notion", conectado: false, disponible: false),
        Conector(id: "hubspot", nombre: "HubSpot", conectado: false, disponible: false),
        Conector(id: "slack", nombre: "Slack", conectado: false, disponible: false),
        Conector(id: "woocommerce", nombre: "WooCommerce", conectado: false, disponible: false),
        Conector(id: "facturama", nombre: "Facturama", conectado: false, disponible: false),
        Conector(id: "mercadopago", nombre: "Mercado Pago", conectado: false, disponible: false),
        Conector(id: "skydropx", nombre: "Skydropx", conectado: false, disponible: false),
        Conector(id: "elevenlabs", nombre: "ElevenLabs", conectado: false, disponible: false),
    ]

    /// Lo último que falló al hablar de integraciones. La pantalla lo pinta y lo limpia.
    private(set) var falloDeConectores: String?

    func cargarConectores() async {
        guard !DemoData.encendido else {
            // La demo enseña interruptores de verdad: unas conectadas, otras por conectar
            // y el resto «muy pronto».
            conectores = DemoData.conectores(catalogo: Self.catalogo); hayConectores = true; return
        }
        switch await GhostyAPI.conectores() {
        case .servidos(let lista):
            conectores = lista
            hayConectores = true
            falloDeConectores = nil
        case .sinSoporte:
            conectores = Self.catalogo
            hayConectores = false
            falloDeConectores = nil
        case .fallo(let motivo):
            // ⚠️ Se CONSERVA lo que ya se había cargado. Pisarlo con el catálogo apagado
            // haría que un error de red se viera como si los conectores se hubieran
            // desconectado solos — y eso manda a la persona a reconectar algo que estaba
            // perfectamente conectado.
            if conectores.isEmpty { conectores = Self.catalogo }
            falloDeConectores = motivo
        }
    }

    func urlDeConexion(_ id: String) async -> URL? { await GhostyAPI.urlDeConexion(id) }

    func desconectar(_ id: String) async {
        let r = await GhostyAPI.desconectar(id)
        guard r.ok else {
            falloDeConectores = "No pude desconectarlo. Inténtalo de nuevo."
            return
        }
        falloDeConectores = r.aviso
        await cargarConectores()
    }

    /// Tras conectar hay que soltar la conversación viva.
    ///
    /// ⚠️ No es cosmético: una sesión ACP **congela su catálogo de herramientas al nacer**
    /// —el MCP pide `tools/list` una sola vez, al arrancar— así que la conversación que ya
    /// existía seguiría sin las tools nuevas por mucho que la caja se haya reiniciado. Y el
    /// modo en que eso se manifiesta es el peor: el agente no dice "no tengo permiso", dice
    /// que la integración no está activa y manda a la persona a arreglar lo que ya está bien.
    func reiniciarSesionTrasConectar() async {
        nuevaConversacion()
        await cargarConectores()
    }

    func cargarAlmacenamiento() async {
        guard !DemoData.encendido else { return }
        almacenamiento = try? await GhostyAPI.almacenamiento()
    }
    let titulos = TitleStore.compartido

    /// Archivos y documentos de la cuenta. ⚠️ NO son del agente: el modelo `File` de
    /// EasyBits no tiene `agentId` y los artefactos se atribuyen al dueño, así que
    /// filtrar por agente sería inventar. La pantalla lo dice.
    var archivos: [EasyBitsClient.RemoteFile] = []
    var documentos: [EasyBitsClient.RemoteDocument] = []
    enum EstadoArchivos: Equatable { case sinPedir, cargando, listo, noPermitido, fallo(String) }
    var estadoArchivos: EstadoArchivos = .sinPedir

    /// Los archivos de la CUENTA en gs: lo subido, lo entregado y las descargas de video,
    /// desde cualquier app (iOS, Mac, /c). Es lo que hace que Artefactos deje de ser «sólo
    /// lo que pasó por este teléfono».
    ///
    /// Arranca con la última lista guardada en disco: Archivos se pinta al instante y
    /// `loadAccountFiles()` la refresca en segundo plano.
    var accountFiles: [Delivery] = LiveAgentStore.guardadosDeCuenta?.map(Delivery.fromAccountFile) ?? []
    /// `true` cuando gs contestó al menos una vez (lista vacía incluida).
    var accountFilesLoaded = false
    /// Hay una lista de la cuenta que enseñar, aunque sea la de disco: sin ella y sin
    /// respuesta todavía, Archivos enseña el cargando en vez de «Todavía nada».
    var accountFilesCached = LiveAgentStore.guardadosDeCuenta != nil
    /// Se está preguntando a gs por la biblioteca de la cuenta.
    var cargandoAccountFiles = false
    /// Ya se preguntó al menos una vez (contestara o no): sin red, el cargando no puede
    /// quedarse girando para siempre.
    var accountFilesIntentado = false

    /// Archivos no tiene nada que enseñar todavía y está por llegar: sólo entonces hay
    /// cargando. Con algo en disco, nunca.
    var accountFilesEsperando: Bool {
        !accountFilesCached && !accountFilesLoaded && (cargandoAccountFiles || !accountFilesIntentado)
    }
    /// Las mismas filas en crudo, por id: hacen falta para reconocer duplicados (`isShadowed`).
    var accountFileRecords: [String: GhostyAPI.ArchivoDeSesion] =
        Dictionary((LiveAgentStore.guardadosDeCuenta ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

    /// La biblioteca de la cuenta que quedó en disco (nada en modo demo).
    private static var guardadosDeCuenta: [GhostyAPI.ArchivoDeSesion]? {
        DemoData.encendido ? nil : GhostyAPI.accountFilesGuardados()
    }

    /// Lo que enseña Artefactos: la biblioteca de la cuenta + lo que llegó en vivo a este
    /// teléfono y todavía no está en ella, sin repetir el mismo archivo dos veces.
    func artifactsList(for agentID: String?) -> [Delivery] {
        let local = deliveries.de(agentID).filter { e in
            !accountFiles.contains { $0.id == e.id || ($0.remoteID != nil && $0.remoteID == e.remoteID) }
                && !Self.isShadowed(e, by: accountFileRecords)
        }
        return (local + accountFiles).sorted { $0.receivedAt > $1.receivedAt }
    }

    /// Los hilos que viven EN LA CAJA, no en este teléfono. Vienen por WebSocket
    /// (`session/list`), así que sobreviven a reinstalar la app y los comparten
    /// todos los clientes del agente.
    /// Qué transporte llevó el último turno, para poder decirlo en pantalla.
    var porSocket = false

    // MARK: - Carga

    /// El correo de la cuenta, para poder enseñarlo en Ajustes.
    var correo: String?

    func cargar() async {
        // Una sesión que caduca a MEDIA charla vuelve al login. Antes sólo se atendía aquí,
        // en el arranque: si el refresh moría al mandar un mensaje, la persona veía «no pude
        // contestarle a tu agente» y una app deslogueada que seguía enseñando el chat.
        Session.alCaducar = { [weak self] in self?.conexion = .sinLlave }
        ClienteGS.alReintentar = { [weak self] texto in
            Task { @MainActor in
                guard let self else { return }
                for c in self.channels.values { for h in c.threads where h.turno != nil { h.turno?.detail = texto } }
            }
        }
        conexion = .cargando
        // Gancho de desarrollo: «se tocó un aviso ANTES de que existiera nada», que es el
        // arranque en frío por push. Un push del simulador arranca la app sin variables,
        // así que este camino sólo se puede ejercitar desde aquí.
        #if DEBUG
        if let aviso = Gancho.valor("GHOSTY_AVISO"),
           let barra = aviso.firstIndex(of: "/") {
            open(agent: String(aviso[..<barra]), session: String(aviso[aviso.index(after: barra)...]))
        }
        // `GHOSTY_AYUDA=<agente>/<conversación>/<navegador>[/<texto>]`: lo que hace el push de «te
        // necesito» (abre la conversación y la toma). En demo sólo pinta el renglón del hilo.
        if let ayuda = Gancho.valor("GHOSTY_AYUDA") {
            let p = ayuda.split(separator: "/", maxSplits: 3).map(String.init)
            if p.count >= 3 {
                let texto = p.count > 3 ? p[3] : "Escribe tú la contraseña, por favor."
                if DemoData.encendido {
                    AgentComputerStore.shared.apply(agent: p[0], conversation: p[1],
                                                    frame: ["sessionId": p[2], "needsHuman": texto])
                } else {
                    open(agent: p[0], session: p[1])
                    AgentComputerStore.shared.openFromPush(agent: p[0], conversation: p[1], browserSessionID: p[2], text: texto)
                }
            }
        }
        // `GHOSTY_CARGA_LENTA=5`: se queda «cargando» 5 s, como una cuenta que baja por red
        // lenta. Es el camino de la intro que el modo demo (listo al instante) nunca toma.
        if let lenta = Gancho.valor("GHOSTY_CARGA_LENTA").flatMap(Double.init) {
            try? await Task.sleep(for: .seconds(lenta))
        }
        #endif

        // Datos falsos y ni un byte de red. Ver `DemoData.swift`: es lo que permite abrir
        // la app en el simulador y TOCARLA sin tener una sesión.
        if DemoData.encendido { cargarDemo(); return }

        // Sin sesión no hay nada que pedir: la app arranca en el login.
        // `GHOSTY_SIN_SESION=1` fuerza el login aunque el simulador tenga llavero: es
        // lo que deja fotografiar esa pantalla en el recorrido.
        guard Session.haySesion, !Gancho.encendido("GHOSTY_SIN_SESION") else { conexion = .sinLlave; return }

        // ⚠️ Lo guardado se pinta ANTES de hablar con nadie. Al arrancar, la app se
        // quedaba en blanco varios segundos esperando a que el servidor dijera qué agentes
        // hay — y la lista de ayer es casi siempre la de hoy. Ahora la conversación
        // aparece de inmediato y se afina cuando llegue la respuesta.
        //
        // Sólo si hay algo que enseñar: sin cuentas guardadas, la espera es honesta.
        let guardadas = Credentials.accounts
        if !guardadas.isEmpty, conexion != .lista {
            cuentas = guardadas
            // ⚠️ También los `Agent`. Se montaban los canales pero `agents` se quedaba
            // vacío hasta que contestara la flota: la cabecera del chat y la lista de
            // conversaciones (que recorre `agents`) salían en blanco esos segundos, así
            // que el «arranque instantáneo» no se veía por ningún lado.
            armarAgentes()
            montarCanales()
        // Gancho de desarrollo: arrancar en una conversación NUEVA, que es el camino que
        // más se rompe —crear sesión y mandar el primer turno— y el que no se puede
        // provocar desde un script sin tocar la pantalla.
        #if DEBUG
        if Gancho.valor("GHOSTY_NUEVA") == "1", let c = canalActivo {
            let h = c.abrir()
            c.activa = h.clave
        }
        #endif
            conexion = .lista
        }

        // La flota la sabe el servidor. Esto es lo que borra el paso de teclear un
        // token y un id: la cuenta ya sabe qué agentes tiene, y si no tiene ninguno,
        // el servidor le provisiona el primero.
        let flota: GhostyAPI.Flota
        do {
            flota = try await GhostyAPI.flota()
        } catch Session.Fallo.caducada {
            conexion = .sinLlave
            return
        } catch {
            conexion = .fallo(error.localizedDescription)
            return
        }

        correo = flota.correo
        cuentas = flota.agentes
        // ⚠️ Gancho de desarrollo: con `GHOSTY_SOLO_AGENTE` la app sólo ve ESE agente.
        // Existe porque verificar contra el servidor de verdad se hace con un token de la
        // cuenta real, y ese token alcanza a TODOS sus agentes — incluida la caja que
        // alguien está usando en su teléfono ahora mismo. Un filtro es más fiable que
        // acordarse de no tocarla.
        #if DEBUG
        if let solo = Gancho.valor("GHOSTY_SOLO_AGENTE"), !solo.isEmpty {
            cuentas = cuentas.filter { $0.id == solo }
            EasyBitsClient.diag("[dev] sólo el agente \(solo): quedan \(cuentas.count)")
        }
        #endif
        Credentials.guardar(cuentas)

        guard !cuentas.isEmpty else {
            // Vacío tiene DOS causas distintas y la persona merece saber cuál: o no se
            // pudo crear el agente, o existe pero todavía no se le puede hablar.
            conexion = .fallo(
                flota.motivoSinAgente
                    ?? (flota.faltanTokens
                        ? "Tu agente se está preparando. Vuelve a intentarlo en un momento."
                        : "Todavía no tienes ningún agente.")
            )
            return
        }

        armarAgentes()
        // El agente activo se conserva entre arranques, pero sólo si sigue existiendo:
        // uno borrado desde la web dejaría la app apuntando a la nada.
        montarCanales()
        conexion = .lista
        openFallbackIfNotOwned()
    }

    /// Ya con la flota del SERVIDOR (no la del caché): si el aviso pendiente es de un agente
    /// que no tienes y trae liga, se abre la liga.
    ///
    /// ⚠️ Las menciones de Teams traen agentId + sessionId de un agente del espacio de Teams
    /// que no está en tu lista: se abría un chat vacío que reintentaba con 404 sin fin
    /// (bliss, 8-oct).
    private func openFallbackIfNotOwned() {
        guard let (agente, _) = pendingNotice, let url = noticeFallback,
              !cuentas.contains(where: { $0.id == agente }) else { return }
        pendingNotice = nil
        noticeFallback = nil
        // Un hilo de la fábrica se abre en la app, en su vista nativa.
        if let route = FactoryStore.shared.route(teamsLink: url) {
            EasyBitsClient.diag("[push] hilo de la fábrica \(url.absoluteString)")
            FactoryStore.shared.pendingRoute = route
            requestedTab = .fabrica
            return
        }
        EasyBitsClient.diag("[push] \(agente.prefix(9)) no es tuyo; abro \(url.absoluteString)")
        #if canImport(UIKit) && !GHOSTY_EXTENSION
        UIApplication.shared.open(url)
        #endif
    }

    /// Los `Agent` de la pantalla a partir de las cuentas. Conserva el estado del que ya
    /// existía (un turno vivo no se pierde por refrescar la flota).
    private func armarAgentes() {
        let antes = agents
        agents = cuentas.enumerated().map { i, c in
            // El tono lo manda gs (`tono`); sin él, la rotación de siempre.
            Agent(id: c.id, name: c.name, tone: c.tonoDeAgente(indice: i),
                  status: antes.first(where: { $0.id == c.id })?.status ?? .idle(since: "listo"),
                  engine: c.motor ?? (c.esAgenteNativo ? "Ghosty Studio" : "EasyBits"),
                  compartidoPor: c.compartidoPor,
                  ultimaActividad: c.ultimaActividad,
                  space: c.space,
                  model: c.model,
                  color: c.color)
        }
        // La extensión de avisos pinta el fantasma del agente que contestó y no tiene cómo
        // saber su tono (sale de la posición en ESTA lista): se lo dejamos en el App Group.
        GrupoDeApp.defaults?.set(Dictionary(agents.map { ($0.id, $0.tone.rawValue) },
                                            uniquingKeysWith: { first, _ in first }),
                                 forKey: "agentTones")
    }

    /// Cierra sesión: revoca en el servidor, borra el llavero y vuelve al login.
    func cerrarSesion() async {
        // Primero el teléfono, con el bearer todavía vivo: ver `Avisos.unregisterDevice`.
        await Avisos.unregisterDevice()
        await Session.cerrarSesion()
        cuentas = []
        agents = []
        for c in channels.values { c.soltar() }
        channels = [:]
        cache.limpiar()
        accountFiles = []
        accountFileRecords = [:]
        accountFilesLoaded = false
        accountFilesCached = false
        accountFilesIntentado = false
        archivos = []
        documentos = []
        estadoArchivos = .sinPedir
        correo = nil
        conexion = .sinLlave
    }

    /// Borra la cuenta y deja la app como recién instalada. Devuelve el aviso si no se pudo.
    func borrarCuenta() async -> String? {
        if let aviso = await GhostyAPI.borrarCuenta() { return aviso }
        await cerrarSesion()
        return nil
    }

    /// Vuelve a pedir la flota al servidor. La usa la pantalla de cuenta.
    func recargarCredencial() async { await cargar() }

    /// Trae archivos y documentos. Con un token de agente el API contesta **401**
    /// —sólo deja mandar mensajes—, y eso se dice en pantalla en vez de mostrar una
    /// lista vacía que parece un fallo.
    /// ¿Tiene esta cuenta forma de listar archivos?
    ///
    /// Es la MISMA regla que aplica `cargarArchivos()`, dicha en un solo sitio para que la
    /// barra de pestañas pueda esconder Artefactos en vez de abrirla y disculparse. El
    /// agente que enrola la app se conecta con otra credencial, así que para él esa
    /// pantalla nunca tuvo nada que enseñar.
    var puedeVerArchivos: Bool {
        cuentas.first(where: { $0.id == selectedAgentID })?.esLlaveDeCuenta ?? false
    }

    func cargarArchivos() async {
        guard !DemoData.encendido else { estadoArchivos = .listo; return }
        guard let cuenta = cuentas.first(where: { $0.id == selectedAgentID }) else { return }
        guard cuenta.esLlaveDeCuenta else { estadoArchivos = .noPermitido; return }
        guard estadoArchivos != .cargando else { return }

        // Con lista ya enseñada se refresca en silencio: pasar por `.cargando` escondía la
        // sección entera y la volvía a pintar.
        let yaHabia = estadoArchivos == .listo
        if !yaHabia { estadoArchivos = .cargando }
        let cliente = EasyBitsClient(apiKey: cuenta.token)
        do {
            async let a = cliente.files(limit: 50)
            async let d = cliente.documents(limit: 50)
            let (nuevosA, nuevosD) = try await (a, d)
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                archivos = nuevosA
                documentos = nuevosD
            }
            estadoArchivos = .listo
        } catch {
            if !yaHabia { estadoArchivos = .fallo(error.localizedDescription) }
        }
    }

    /// Trae la biblioteca de la cuenta. Best-effort: sin red se queda la última lista.
    /// Lo guardado ya está pintado (ver `accountFiles`): esto sólo refresca, y los cambios
    /// entran animados en vez de repintar la lista.
    func loadAccountFiles() async {
        guard !DemoData.encendido else { return }
        guard !cargandoAccountFiles else { return }
        cargandoAccountFiles = true
        defer { cargandoAccountFiles = false; accountFilesIntentado = true }
        guard let files = await GhostyAPI.accountFiles() else { return }
        let nuevas = files.map(Delivery.fromAccountFile)
        // Las filas van por id: lo que no cambió se queda quieto y sólo se animan las altas,
        // bajas y reordenamientos.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { accountFiles = nuevas }
        accountFileRecords = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        accountFilesLoaded = true
        accountFilesCached = true
    }

    /// Borra un archivo de la cuenta (y su tarjeta en los hilos de este teléfono).
    ///
    /// ⚠️ Si gs no lo borró, NO se quita de la lista: dejar la fila fuera y el objeto dentro
    /// es el huérfano que el borrado viene a evitar.
    @discardableResult
    func deleteAccountFile(_ e: Delivery) async -> Bool {
        guard let remoteID = e.remoteID else { borrarEntrega(e.id); return true }
        switch await GhostyAPI.borrarArchivo(remoteID) {
        case .hecho:
            withAnimation(Self.alBorrar) { accountFiles.removeAll { $0.remoteID == remoteID } }
            CacheDeImagenes.olvidar(remoteID)
            borrarEntrega(e.id)
            falloAlBorrar = nil
            return true
        case .sinSoporte:
            falloAlBorrar = "Tu servidor todavía no sabe borrar archivos. No se tocó nada."
            return false
        case .fallo(let motivo):
            falloAlBorrar = motivo
            return false
        }
    }

    /// ¿Esta entrega local es la MISMA que un archivo de la cuenta? Una descarga de video
    /// llega primero como ```eb-file``` con URL de 7 días, y gs la registra con la key que
    /// va dentro de esa URL. Sin esto el hilo enseñaba dos tarjetas, y la vieja dejaba de
    /// abrir a la semana.
    /// Una entrega de la CUENTA que la lista del hilo ya no trae: gs la dejó fuera por ser
    /// más vieja que la cola que se pidió. Coserla al final es lo que hacía que un archivo de
    /// hace semanas apareciera como recién enviado (testers, 1-oct). Sólo cuando la lista ya
    /// viene ubicada (`despuesDe`): con un gs viejo no se sabe y se conserva.
    static func leftOutByServer(_ e: Delivery, archivos: [String: GhostyAPI.ArchivoDeSesion]) -> Bool {
        guard let id = e.remoteID, archivos.values.contains(where: { $0.despuesDe != nil }) else { return false }
        return !archivos.values.contains { $0.id == id }
    }

    static func isShadowed(_ e: Delivery, by files: [String: GhostyAPI.ArchivoDeSesion]) -> Bool {
        guard e.remoteID == nil, let url = e.url?.removingPercentEncoding else { return false }
        return files.values.contains { f in
            guard let key = f.objectKey, !key.isEmpty else { return false }
            return url.contains("/\(key)")
        }
    }

    /// La liga viene firmada y caduca en una hora, así que se pide al abrir.
    func ligaDeArchivo(_ id: String) async -> URL? {
        guard let cuenta = cuentas.first(where: { $0.id == selectedAgentID }),
              cuenta.esLlaveDeCuenta else { return nil }
        return try? await EasyBitsClient(apiKey: cuenta.token).readURL(fileID: id)
    }

    /// Cambia de agente. **No cancela nada**: el canal del que dejas atrás sigue con
    /// su socket abierto y su turno corriendo, y al volver está donde lo dejaste.
    ///
    /// ⚠️ Esto ANTES cerraba el socket y vaciaba el hilo, así que irte con otro agente
    /// mataba el trabajo del primero sin decirlo. Era el fallo mudo de siempre: la
    /// pantalla no enseñaba ningún error, simplemente no volvía la respuesta.
    func seleccionar(_ id: String) {
        guard id != selectedAgentID, let cuenta = cuentas.first(where: { $0.id == id }) else { return }
        // El momento con contexto para pedir el permiso de notificaciones: acabas de
        // dejar a alguien trabajando y te vas. Al arrancar no significa nada y se rechaza.
        if canalActivo?.trabajando == true { Avisos.pedirPermisoSiHaceFalta() }
        if channels[id]?.threads.isEmpty == true { channels[id]?.abrir() }
        if channels[id] == nil { channels[id] = AgentChannel(cuenta: cuenta) }
        Credentials.activar(id)
        selectedAgentID = id
        sinVer.remove(id)
        // Su hilo ya no se baja en la ronda de la flota: se trae al mirarlo.
        if let hilo = channels[id]?.hilo, hilo.sesionID != nil, !hilo.trabajando { refresh(hilo) }
    }

    /// Empieza de cero con este agente. Suelta el `sessionId`, así que la caja abre
    /// un hilo nuevo y no arrastra el contexto anterior.
    /// Empieza un hilo NUEVO en la caja.
    ///
    /// ⚠️ Por HTTP esto era imposible y por eso apendaba: EasyBits siempre usa la
    /// única sesión ACP del agente. Sólo `session/new` por WebSocket crea un hilo.
    /// ⚠️ **Añade** una conversación, ya no vacía la que había. Vaciarla era lo que hacía
    /// imposible pedirle dos cosas al mismo agente: la anterior desaparecía de la pantalla
    /// aunque su turno siguiera corriendo, y su respuesta acababa cayendo en la nueva.
    ///
    /// La sesión de la caja NO se crea aquí: se crea al mandar el primer mensaje. Crearla
    /// antes deja hilos vacíos en la caja cada vez que alguien toca el botón y cambia de
    /// idea.
    func nuevaConversacion() {
        guard let canal = canalActivo else { return }
        // Si la que miras ya está vacía y sin estrenar, no se abre otra igual.
        if let h = canal.hilo, h.mensajes.isEmpty, h.sesionID == nil { return }
        canal.abrir()
        canal.podar()
    }

    /// Cambia de conversación DENTRO del mismo agente. No cancela nada.
    func focus(_ hilo: ChatThread, agent agentID: String? = nil) {
        let id = agentID ?? selectedAgentID
        if id != selectedAgentID { seleccionar(id) }
        channels[id]?.activa = hilo.clave
        hilo.visto = true
        if let sid = hilo.sesionID { VistoHasta.marcar(id, sid); marcasDeLectura += 1 }
    }

    // MARK: - Ponerse al día

    /// La app vuelve a estar delante.
    ///
    /// ⚠️ Aquí vivían trescientas líneas: recoger, reintentar con espera creciente, apuntar
    /// deudas en disco, clasificar errores de red para adivinar si el trabajo seguía vivo.
    /// Todo eso existía porque el turno era del TELÉFONO y había que rescatarlo. Ahora el
    /// turno es del servidor: no hay nada que rescatar, sólo que preguntar.
    ///
    /// El reposo no es una excepción que reparar — es el estado normal de un teléfono.
    func volverDelFondo() async {
        Keychain.migrarAccesibilidad()
        GrupoDeApp.espejarConsentimiento()
        repasarLaFlota(forzado: true)
        startAccountEvents()
        flushFeedback()
    }

    /// Al irse al fondo: el stream de la cuenta se suelta (iOS lo cortaría de todos modos).
    func irAlFondo() { accountEvents.stop() }

    /// Escucha la cuenta entera (sync v2): lo que pase en otra superficie llega en vivo.
    func startAccountEvents() {
        guard syncV2, !DemoData.encendido, Session.haySesion else { return }
        accountEvents.onEvent = { [weak self] e in self?.handleAccountEvent(e) }
        // Lo que pasó mientras el stream estaba caído no llega como aviso: al (re)conectar,
        // las listas de todos en una llamada y lo nuevo de lo que miras.
        accountEvents.onConnected = { [weak self] in self?.catchUpAfterReconnect() }
        accountEvents.start()
    }

    private var lastReconnectCatchUp: Date?

    private func catchUpAfterReconnect() {
        // La primera conexión ya la cubre la ronda de la flota.
        defer { lastReconnectCatchUp = Date() }
        guard lastReconnectCatchUp != nil else { return }
        let allChannels = Array(channels.values)
        Task { [weak self] in
            if let self, self.syncV2, await self.runAccountSync() {
                if let canal = self.canalActivo, let hilo = canal.hilo { await self.traerLaConversacion(hilo, de: canal) }
                return
            }
            guard let self, let any = allChannels.first,
                  let client = try? await self.asegurarSocket(any) as? ClienteGS,
                  let lists = try? await client.listsForAgents(allChannels.map(\.cuenta.id)) else { return }
            for channel in allChannels { if let l = lists[channel.cuenta.id] { self.applyList(l, to: channel) } }
            if let canal = self.canalActivo, let hilo = canal.hilo { await self.traerLaConversacion(hilo, de: canal) }
        }
    }

    /// Algo cambió en una conversación (otro teléfono, la Mac, un turno programado). Se junta
    /// un respiro por conversación: un turno emite varios avisos seguidos.
    private func handleAccountEvent(_ e: AccountEvents.Event) {
        let key = "\(e.agentID)/\(e.sessionID)"
        accountRefresh[key]?.cancel()
        accountRefresh[key] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, let canal = self.channels[e.agentID] else { return }
            self.accountRefresh[key] = nil
            // Orden, título, estado del turno, permiso: el delta de la cuenta (o la lista).
            if !(await self.runAccountSync()),
               let client = try? await self.asegurarSocket(canal) as? ClienteGS,
               let list = try? await client.listsForAgents([e.agentID])[e.agentID] {
                self.applyList(list, to: canal)
            }
            // Un subagente pudo avanzar después del run: su lista es `state` de AG-UI y se repide.
            #if os(iOS)
            SubagentsLayer.shared.poke(agent: e.agentID, session: e.sessionID)
            #endif
            // Y lo nuevo de esa conversación: en memoria, por delta; si no, su cola para
            // el renglón de Chats.
            if let hilo = canal.hilo(sesion: e.sessionID) {
                await self.traerLaConversacion(hilo, de: canal)
            } else if let s = canal.remoteSessions.first(where: { $0.id == e.sessionID }) {
                await self.precargar(s, de: canal, force: true)
            }
        }
    }

    /// Cuándo se preguntó por última vez por TODOS los agentes.
    private var ultimoRepaso: Date?

    /// Preguntar por todos los agentes, no sólo por el que miras.
    ///
    /// Es lo que hace que la lista sepa del trabajo que empezó en otra superficie: el
    /// estado vive en `GET /conversations`, así que basta con volver a pedirlo.
    ///
    /// ⚠️ NO hay temporizador. Un repaso periódico despierta la radio con la pantalla
    /// apagada —lo peor para la batería en iOS— y no arregla nada: nadie mira una lista
    /// que no tiene delante. Se pregunta al volver del fondo y al entrar a la lista.
    /// ⚠️ Con freno: entrar y salir de la pestaña tres veces no son tres rondas de GET por
    /// agente. Volver del fondo sí fuerza, que ahí sí pudo pasar cualquier cosa.
    func repasarLaFlota(forzado: Bool = false) {
        guard !DemoData.encendido, Session.haySesion else { return }
        // 20 s, como WhatsApp: volver a «Chats» pinta lo que hay y sólo va a la red si
        // pasó más que eso.
        if !forzado, let u = ultimoRepaso, Date().timeIntervalSince(u) < 20 { return }
        // Al arrancar llegan dos seguidas (montar los canales y volver al frente): la segunda
        // cancelaba a la primera a medio camino (`-999`). Con una ronda de hace segundos basta.
        if let u = ultimoRepaso, Date().timeIntervalSince(u) < 3 { return }
        ultimoRepaso = Date()
        catchUpFleet(Array(channels.values))
    }

    /// La ronda de la flota en curso. Ver `catchUpFleet`.
    private var fleetRound: Task<Void, Never>?

    /// Pone al día varios agentes: primero el del push pendiente (o el que miras), solo; los
    /// demás de 3 en 3.
    ///
    /// ⚠️ Todos a la vez eran ~17 GETs + 17 SSE contra gs: ninguno contestaba en 15 s
    /// (-1001), reintentaban, y la conversación de un push esperaba en esa cola —hasta
    /// minutos— porque su propia petición se saltaba con «ya se está trayendo» (8-oct).
    private func catchUpFleet(_ list: [AgentChannel]) {
        var rest = list
        let firstID = pendingNotice?.0 ?? selectedAgentID
        let first = rest.firstIndex(where: { $0.cuenta.id == firstID }).map { rest.remove(at: $0) }
        fleetRound?.cancel()
        ultimoRepaso = Date()
        fleetRound = Task { [weak self] in
            guard let self, !DemoData.encendido, Session.haySesion else { return }
            // ⚠️ Las listas de TODOS en una llamada (`/me/conversations?agentes=`). Los demás
            // agentes sólo actualizan su lista: su hilo se baja al abrirlo (`seleccionar`) y
            // su SSE sólo se abre si tiene un turno corriendo. Antes cada agente bajaba su
            // hilo y abría su SSE: 17 + 17 contra gs al volver al frente (8-oct).
            let anyChannel = first ?? rest.first
            var lists: [String: [ACPClient.Session]] = [:]
            // Sync v2: lo que cambió desde el cursor, de todos, en una llamada.
            if self.syncV2, await self.runAccountSync() {
                if let first { await self.catchUp(first, list: first.remoteSessions) }
                return
            }
            if let anyChannel, let client = try? await self.asegurarSocket(anyChannel) as? ClienteGS {
                lists = (try? await client.listsForAgents(([first].compactMap { $0 } + rest).map(\.cuenta.id))) ?? [:]
            }
            if let first { await self.catchUp(first, list: lists[first.cuenta.id]) }
            if Task.isCancelled { return }
            for channel in rest {
                if let list = lists[channel.cuenta.id] {
                    self.applyList(list, to: channel)
                } else if lists.isEmpty {
                    // Sin la llamada de todos (gs viejo o falló): la de cada uno, de 3 en 3.
                    await self.catchUpListOnly(channel)
                }
            }
        }
    }

    /// Nos despertó un push: traer esa conversación y ya. Devuelve si trajo algo nuevo.
    ///
    /// ⚠️ Con presupuesto corto por fuera (lo pone quien llama): iOS da unos segundos a
    /// una app despertada en el fondo y castiga —en silencio— a la que se pasa.
    func recogerYa(agente agentID: String, sesion sid: String) async -> Bool {
        guard !DemoData.encendido, Session.haySesion else { return false }
        // ⚠️ En FRÍO no hay canales: iOS arrancó la app en el fondo sólo para esto. Se
        // montan del caché (sin red) y se abre la conversación del aviso si no estaba;
        // antes este `guard` devolvía `false` y el push silencioso no traía nada justo
        // cuando la app llevaba horas cerrada, que es cuando más hacía falta.
        if channels.isEmpty {
            let guardadas = Credentials.accounts
            guard !guardadas.isEmpty else { return false }
            cuentas = guardadas
            montarCanales()
        }
        guard let canal = channels[agentID] else { return false }
        let hilo = canal.hilo(sesion: sid) ?? canal.abrir(sid)
        let antes = hilo.mensajes.count
        await traerLaConversacion(hilo, de: canal)
        let hayNuevo = hilo.mensajes.count != antes
        // El punto de la pestaña, si mientras dormías contestó algo que no estabas
        // mirando. ⚠️ NO se pide aquí la lista de conversaciones: esto corre con unos
        // segundos de presupuesto que da iOS, y ya gastó uno trayendo el hilo.
        if hayNuevo, hilo.clave != hiloActivo?.clave { sinVer.insert(agentID) }
        return hayNuevo
    }

    /// Un aviso pide ir a una conversación. Es la ÚNICA entrada: el destino se guarda
    /// como ESTADO y se aplica en cuanto haya a dónde ir.
    ///
    /// ⚠️ Antes viajaba como evento (`NotificationCenter`) y se perdía en arranque en
    /// frío: el aviso se tocaba antes de que la vista se hubiera suscrito, y
    /// `seleccionar` fallaba en silencio si las cuentas no habían cargado. Resultado:
    /// tocar un aviso abría la app en la conversación de siempre, como si fuera de ésa.
    func open(agent: String, session: String, fallback: URL? = nil) {
        linkRequests += 1
        pendingNotice = (agent, session)
        noticeFallback = fallback
        applyPendingNotice()
        // ⚠️ Un agente creado DESPUÉS de la última carga (en la web, en otra superficie)
        // no está en `cuentas`: el aviso se quedaba guardado esperando un `montarCanales`
        // que no llega hasta reabrir la app, y tocar el push no hacía nada. Con la app ya
        // lista se vuelve a pedir la flota; la carga en frío lo resuelve sola.
        if pendingNotice != nil, case .lista = conexion, !DemoData.encendido {
            EasyBitsClient.diag("[push] \(agent.prefix(9)) no está en la lista; la vuelvo a pedir")
            Task { await cargar() }
        }
    }

    /// Si hay destino y ya existen las cuentas y el canal, se va. Si no, se queda
    /// guardado y `montarCanales` lo vuelve a intentar.
    ///
    /// ⚠️ Se pide ESTA conversación por su id, no «la activa». Pedir la activa justo
    /// después de cambiarla es una carrera que se pierde: el aviso te llevaba al sitio
    /// correcto y el hilo aparecía vacío.
    func applyPendingNotice() {
        guard let (agentID, sesion) = pendingNotice,
              cuentas.contains(where: { $0.id == agentID }),
              let canal = channels[agentID] else { return }
        pendingNotice = nil
        noticeFallback = nil
        let hilo = canal.hilo(sesion: sesion) ?? canal.abrir(sesion)
        EasyBitsClient.diag("[push] abro \(sesion) de \(agentID.prefix(9)) (\(hilo.mensajes.count) mensajes en caché)")
        focus(hilo, agent: agentID)
        requestedTab = .chat
        guard !DemoData.encendido else { return }
        Task { [weak self, weak canal] in
            guard let self, let canal else { return }
            await self.traerLaConversacion(hilo, de: canal)
            self.engancharse(hilo, de: canal)
        }
    }

    /// Vuelve a pedir el hilo que no se pudo traer (botón «Reintentar» de la vista).
    func retryLoad(_ hilo: ChatThread) { refresh(hilo) }

    /// Trae del servidor lo último de una conversación que ya estaba abierta en memoria.
    ///
    /// ⚠️ Entrar desde Chats a una abierta sólo la MIRABA: el aviso de «contestó» llegaba,
    /// la lista lo decía, y adentro seguía lo viejo hasta que otra cosa la refrescara.
    /// `ponerseAlDia` sólo trae la activa de cada agente; las demás abiertas se quedaban
    /// con su caché.
    func refresh(_ hilo: ChatThread) {
        guard let canal = canalDe(hilo) else { return }
        Task { [weak self, weak canal] in
            guard let self, let canal else { return }
            await self.traerLaConversacion(hilo, de: canal)
            self.engancharse(hilo, de: canal)
        }
    }

    // MARK: - Lo que llega de la hoja de compartir

    /// Lo que la extensión «Enviar a Ghosty» dejó para abrir en el compositor, esperando
    /// a que haya agentes montados (arranque en frío).
    private var compartidoPendiente: BuzonCompartido.Recibido?
    /// Ya aplicado: el compositor lo absorbe (adjuntos + texto) y lo limpia.
    var compartidoListo: BuzonCompartido.Recibido?

    /// Un enlace `com.fixtergeek.ghostyapp://…`. Misma doctrina que `irA`: el destino es
    /// ESTADO y se aplica cuando haya a dónde ir.
    func openLink(_ link: GhostyLink) {
        switch link {
        case .conversation(let agent, let session):
            open(agent: agent, session: session)
        case .shared(let id):
            linkRequests += 1
            guard let r = BuzonCompartido.tomar(id) else {
                EasyBitsClient.diag("[compartir] el paquete \(id.prefix(8)) ya no existe")
                return
            }
            compartidoPendiente = r
            aplicarCompartido()
        case .factoryRun(let space, let id):
            openFactory(FactoryRoute(slug: space, id: id))
        case .factoryThread(let space, let room, let thread):
            openFactory(FactoryRoute(slug: space, target: .thread(room: room, id: thread)))
        }
    }

    /// La pestaña Fábrica con esa vista ya abierta. No espera a que carguen los espacios:
    /// `FactoryHomeView` abre `pendingRoute` y la vista del pedido se carga sola por su id.
    private func openFactory(_ route: FactoryRoute) {
        linkRequests += 1
        FactoryStore.shared.pendingRoute = route
        requestedTab = .fabrica
    }

    /// Conversación NUEVA con el agente elegido en la hoja, y lo compartido al compositor.
    func aplicarCompartido() {
        guard let r = compartidoPendiente, case .lista = conexion, !channels.isEmpty else { return }
        compartidoPendiente = nil
        if let a = r.agente, channels[a] != nil { seleccionar(a) }
        nuevaConversacion()
        requestedTab = .chat
        compartidoListo = r
    }

    /// «Seguir en un chat nuevo» desde un hilo largo: gs abre uno enlazado y se pasa a él.
    /// Devuelve el fallo a enseñar, o `nil`.
    func seguirEnChatNuevo(_ hilo: ChatThread) async -> String? {
        guard let sid = hilo.sesionID, let canal = canalDe(hilo) else { return "No encuentro esta conversación." }
        do {
            guard let gs = try await asegurarSocket(canal) as? ClienteGS else { return "Este agente no permite seguir en otro chat." }
            let nuevo = try await gs.continuar(sid)
            let h = canal.abrir(nuevo)
            h.vieneDe = sid
            h.continuadoAqui = true
            h.visto = true
            focus(h, agent: canal.cuenta.id)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Integraciones ya no es pestaña: vive en Perfil. Quien quiera llevar ahí (el chip del
    /// chat, un enlace) lo pide con esto y Perfil abre la hoja y lo limpia.
    var integracionesPedidas = false

    /// Integraciones encima de DONDE ESTÉS (el chip del chat). La pinta la raíz.
    /// ⚠️ Antes llevaba a Perfil y abría ahí la hoja: al cerrarla ya no estabas en el chat
    /// donde la abriste (bliss, 7-oct).
    var showIntegrationsOverlay = false

    func abrirIntegraciones() {
        showIntegrationsOverlay = true
    }

    /// El aviso que se tocó antes de que la app tuviera conversaciones que enseñar.
    private var pendingNotice: (agente: String, sesion: String)?
    /// La liga a abrir si el agente del aviso resulta no ser tuyo (avisos de Teams).
    private var noticeFallback: URL?
    /// A qué pestaña quiere llevar el último aviso. La raíz lo lee y lo limpia.
    var requestedTab: GhostyTab?
    /// Cuántas veces un aviso o una liga pidió llevarte a algún lado. Sólo sirve para
    /// enterarse de que pasó: la intro de arranque se quita en cuanto cambia, para no
    /// hacer esperar a quien abrió la app tocando un aviso.
    private(set) var linkRequests = 0

    // MARK: - «Enviar a un chat» (desde Archivos)

    /// Archivos de la cuenta que esperan al compositor del chat elegido. Viajan por id
    /// (`fileId`), sin volver a subirse; el compositor los toma y vacía esto. Nunca se
    /// mandan solos: quedan adjuntos para que la persona escriba y envíe.
    var archivosParaElChat: [Adjunto] = []
    /// La raíz enseña el selector tipo «Reenviar» (chats recientes + «Nuevo chat con…»).
    var eligiendoChatParaArchivos = false
    /// «Nuevo chat con…» con más de un agente: la raíz pregunta a quién.
    var eligiendoAgenteParaArchivos = false

    func enviarAUnChat(_ e: Delivery) {
        guard let id = e.remoteID else { return }
        let f = GhostyAPI.ArchivoDeSesion(id: id, nombre: e.title, mime: e.mime ?? "application/octet-stream",
                                          bytes: e.bytesRemotos ?? 0, segundos: nil, onda: nil)
        archivosParaElChat = [Adjunto(deBiblioteca: f)]
        eligiendoChatParaArchivos = true
    }

    /// «Nuevo chat con…»: el flujo de siempre (agente → conversación nueva).
    func nuevoChatConArchivos() {
        if agents.count == 1, let unico = agents.first { enviarArchivosA(unico.id) }
        else { eligiendoAgenteParaArchivos = true }
        eligiendoChatParaArchivos = false
    }

    /// Ya abierto el chat elegido: a la pestaña del chat; el compositor recoge los archivos.
    func archivosListosEnElChat() {
        eligiendoChatParaArchivos = false
        requestedTab = .chat
    }

    /// Ya elegido el agente: conversación nueva y al chat; el compositor recoge los archivos.
    func enviarArchivosA(_ agente: String) {
        eligiendoAgenteParaArchivos = false
        seleccionar(agente)
        nuevaConversacion()
        requestedTab = .chat
    }

    /// Qué conversaciones hay, qué se dijo en la que miras, y volver a escucharla.
    func ponerseAlDia(_ canal: AgentChannel) {
        Task { [weak self, weak canal] in
            guard let self, let canal else { return }
            await self.catchUp(canal)
        }
    }

    private func catchUpListOnly(_ channel: AgentChannel) async {
        if let list = await sessionsFor(channel, given: nil) { applyList(list, to: channel) }
    }

    /// Lo mismo que `ponerseAlDia`, esperando a que termine.
    private func catchUp(_ channel: AgentChannel, list: [ACPClient.Session]? = nil) async {
        guard !DemoData.encendido, Session.haySesion else { return }
        do {
            // La lista la tiene el SERVIDOR. El caché del teléfono es para pintar algo
            // mientras llega, no para decidir qué existe: si la app muere de golpe, lo
            // último que escribiste no llegó ni a guardarse.
            // ⚠️ La conversación que se MIRA va primero y en paralelo con la lista. Antes
            // iba detrás de `sesiones()` y del enganche: al volver de un push la pantalla
            // se quedaba quieta varios segundos y luego aparecía todo de golpe.
            let visible = channel.hilo
            async let traida: Void = {
                if let visible { await self.traerLaConversacion(visible, de: channel) }
            }()
            // ⚠️ Una lista VACÍA también es una respuesta (antes se ignoraba, y una cuenta
            // recién limpiada seguía enseñando su caché para siempre). Lo que no es
            // respuesta es `nil`: fallo de red, y ahí no se toca nada.
            if let frescas = await sessionsFor(channel, given: list) {
                applyList(frescas, to: channel)
            }
            await traida
            guard let hilo = channel.hilo else { return }
            // Si la activa cambió mientras tanto (arranque en frío), se trae ahora.
            if hilo !== visible { await self.traerLaConversacion(hilo, de: channel) }
            self.engancharse(hilo, de: channel)
        }
    }

    private func sessionsFor(_ channel: AgentChannel, given list: [ACPClient.Session]?) async -> [ACPClient.Session]? {
        if let list { return list }
        guard let client = try? await asegurarSocket(channel) else { return nil }
        return try? await client.sesiones()
    }

    /// Lo que dice el servidor de las conversaciones de un agente: la lista, su último turno
    /// y cuáles ya no existen. NO baja ningún hilo ni abre SSE (salvo un turno corriendo).
    private func applyList(_ frescas: [ACPClient.Session], to channel: AgentChannel) {
        do {
            do {
                channel.remoteSessions = frescas
                channel.estadoHilos = .listo
                self.cache.guardarLista(frescas, de: channel.cuenta.id)
                for f in frescas {
                    if let h = channel.hilo(sesion: f.id) { self.aplicarUltimoTurno(f.lastTurn, a: h, de: channel) }
                    else { self.marcarSinVerRemota(f, agente: channel.cuenta.id) }
                }
                // Y las abiertas que el servidor YA NO tiene (borradas desde otro sitio) se
                // cierran aquí. Se respeta la que trabaja y la que aún no tiene sesión.
                let vivas = Set(frescas.map(\.id))
                for h in channel.threads where h.turno == nil {
                    guard let sid = h.sesionID, !vivas.contains(sid) else { continue }
                    // ⚠️ La que ESTÁS MIRANDO no se cierra aunque no venga en la lista.
                    // La lista de gs excluye las conversaciones sin mensajes todavía
                    // (`conversationWhereFor`), así que una recién nacida en la Mac —a la
                    // que acabas de llegar tocando su push— no aparece: se cerraba delante
                    // de ti y, si era la única, se abría otra en blanco. Tocabas el aviso
                    // de una respuesta y acababas en una conversación nueva y vacía.
                    guard h.clave != channel.activa else {
                        EasyBitsClient.diag("[hilos] \(sid) no está en la lista pero la estás mirando: se respeta")
                        continue
                    }
                    EasyBitsClient.diag("[hilos] \(sid) ya no está en el servidor: se cierra")
                    self.cache.olvidarAbierta(sid, de: channel.cuenta.id)
                    channel.cerrar(h)
                }
                // ⚠️⚠️ NUNCA se cambia de conversación por debajo. Esto llevaba a la
                // persona a otra conversación mientras escribía —«se borró el historial al
                // enviar»: no se borraba, es que le cambiábamos el hilo delante y el suyo
                // se quedaba atrás con su mensaje dentro—. Cambiar de conversación lo hace
                // quien toca la pantalla, nunca una respuesta de red que llega tarde.
                //
                // Sólo se abre una si NO hay ninguna, que es el arranque en frío.
                if channel.threads.isEmpty {
                    if let primera = frescas.first { channel.activa = channel.abrir(primera.id).clave }
                    else { channel.abrir() }
                }
            }
        }
    }

    /// Aplica al hilo lo que el SERVIDOR dice de su último turno: contestó, falló o sigue.
    ///
    /// ⚠️ Sólo si no hay turno local vivo: el local es más fresco que cualquier lista.
    /// Es lo que hace de la lista un buzón aunque la respuesta llegara con la app cerrada
    /// —y lo que pinta el cartel rojo cuando gs cortó un turno mudo, que el replay de la
    /// caja (sólo texto) no sabe contar.
    private func aplicarUltimoTurno(_ u: ACPClient.LastTurn?, a hilo: ChatThread, de canal: AgentChannel) {
        guard let u, hilo.turno == nil, let sid = hilo.sesionID else { return }
        switch u.estado {
        case "running", "queued":
            // Sigue allá y no lo estamos oyendo: a escuchar.
            if hilo.enVuelo == nil { engancharse(hilo, de: canal) }
        case "error":
            hilo.fallo = u.error ?? "El turno falló."
            hilo.interrumpido = false
            hilo.termino = u.finishedAt
        case "stopped":
            hilo.fallo = nil
            hilo.interrumpido = false
            hilo.termino = u.finishedAt
        default: // done
            hilo.fallo = nil
            hilo.interrumpido = false
            hilo.termino = u.finishedAt
            if let fin = u.finishedAt {
                hilo.visto = (VistoHasta.de(canal.cuenta.id, sid) ?? .distantPast) >= fin
                if !hilo.visto { sinVer.insert(canal.cuenta.id) }
            }
        }
    }

    /// Una conversación que NO tienes abierta aquí también puede haber contestado.
    ///
    /// ⚠️ Antes se ignoraban: el agente terminaba algo que le encargaste desde la Mac y la
    /// pestaña no encendía el punto hasta que abrías ese hilo —que es justo lo que no ibas
    /// a hacer si nada te avisaba—.
    /// ⚠️ NO se abre el hilo para averiguarlo: eso cuesta un GET por conversación y llena
    /// la barra de conversaciones que nadie pidió. La fila de la lista ya trae la fecha.
    func marcarSinVerRemota(_ s: ACPClient.Session, agente: String) {
        guard let u = s.lastTurn, !u.isAlive, let fin = u.finishedAt else { return }
        let visto = VistoHasta.de(agente, s.id) ?? .distantPast
        if fin > visto { sinVer.insert(agente) }
    }

    /// Lo que se dijo en esta conversación, según el servidor.
    ///
    /// ⚠️ NO pisa lo que hay si viene vacío ni si el hilo creció mientras preguntábamos:
    /// las dos cosas dejaron una conversación en blanco alguna vez.
    /// Conversaciones que ya se están trayendo ahora mismo.
    ///
    /// ⚠️ Al llegar por un push se pedía la MISMA conversación cuatro veces seguidas
    /// (medido: 26.885, 27.038, 27.272 y 27.287): el aviso la pide, `ponerseAlDia` la
    /// pide otra vez por ser la visible, y el refresco de la lista otra por cada vuelta.
    /// Como el cliente es un actor, esas copias se ponen en fila y retrasan justo lo que
    /// la persona está esperando ver.
    ///
    /// ⚠️ La llave es AGENTE + sesión. Los ids de gs (`20260926_4`) se REPITEN entre agentes:
    /// con sólo la sesión, traer la `20260926_4` de un agente saltaba en silencio la del
    /// otro, y abrir su push se quedaba en «Trayendo la conversación…» para siempre
    /// (medido 2026-09-26: Moon y Flicker-test, mismo día, mismo número).
    private var trayendo: Set<String> = []

    private func traerLaConversacion(_ hilo: ChatThread, de canal: AgentChannel, legacy: Bool = false) async {
        if syncV2, !legacy { await pullThread(hilo, de: canal); return }
        guard let sid = hilo.sesionID else { return }
        let llave = "\(canal.cuenta.id)|\(sid)"
        // ⚠️ Si ya viaja, se ESPERA a que llegue en vez de volver al instante: quien llama
        // (abrir un push) se engancha justo después, y lo hacía sobre el hilo sin traer.
        if trayendo.contains(llave) {
            EasyBitsClient.diag("[hilo] \(sid): ya se está trayendo; espero esa")
            while trayendo.contains(llave), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            return
        }
        trayendo.insert(llave)
        defer { trayendo.remove(llave) }
        hilo.loadError = nil
        let antes = hilo.mensajes.count
        // ⚠️ Si le escribes mientras esto viaja, lo que llegue es de ANTES de tu mensaje.
        let sendsAtStart = hilo.sendCount
        func stale() -> Bool {
            guard hilo.sendCount != sendsAtStart else { return false }
            EasyBitsClient.diag("[hilo] \(sid): la copia se pidió antes de tu envío; se descarta")
            return true
        }
        do {
            let cliente = try await asegurarSocket(canal)
            // Los archivos de la sesión llegan DENTRO del historial (un viaje menos); con un gs
            // que no los manda, se piden aparte (ver `archivosDeHilo`).
            let replayOpcional = try await cliente.cargar(sid, cwd: "/data/work")
            if let gs = cliente as? ClienteGS, let l = await gs.largoDelHilo(sid) {
                hilo.largo = l.largo
                hilo.vieneDe = l.vieneDe
            }
            if stale() { return }
            guard let replay = replayOpcional else {
                // Sin historial porque hay un turno vivo: lo que pasa AHORA lo trae el
                // SSE, así que hay que estar escuchando aunque no haya nada que pintar
                // todavía. Sin esto, llegar por un push a una conversación que este
                // teléfono nunca abrió dejaba la pantalla en blanco.
                EasyBitsClient.diag("[hilo] \(sid): sin historial (¿turno vivo?); me engancho al SSE")
                if await cliente.faltaHistorial(de: sid) { engancharse(hilo, de: canal) }
                return
            }
            let archivos = await archivosDeHilo(cliente, sesion: sid, agente: canal.cuenta.id)
            var mensajes = ReplayToMessages.convertir(replay, archivos: archivos)
            // Las entregas se cosen aquí: el hilo que devuelve el servidor es texto, y la
            // foto que te entregó el agente vive en este teléfono.
            for e in deliveries.forSession(sid, agent: canal.cuenta.id) where !mensajes.contains(where: { $0.id == "entrega-\(e.id)" }) && !Self.isShadowed(e, by: archivos) && !Self.leftOutByServer(e, archivos: archivos) {
                mensajes.append(Message(id: "entrega-\(e.id)", kind: .entrega(e)))
            }
            // El servidor es la verdad del hilo: se SUSTITUYE, no se compara. Aquí hubo
            // un «no piso si viene con menos» que dejaba conversaciones sin refrescar y
            // un dedupe por texto que borró historial de verdad. Lo único que se
            // conserva es la burbuja del turno EN CURSO (`turno-<id>`), que el servidor
            // todavía no ha cerrado; si el historial ya trae su texto parcial como último
            // mensaje del agente, se quita esa copia y gana la que sigue creciendo.
            guard !mensajes.isEmpty else {
                EasyBitsClient.diag("[hilo] \(sid): el servidor no trajo mensajes")
                // ⚠️ Sin esto se quedaba en «Trayendo la conversación…» para siempre: una
                // conversación borrada (o de un turno de prueba) contesta vacía, no con error,
                // y abrir su push dejaba el spinner girando (2026-09-26).
                // Una seguida de otra nace vacía a propósito: no es un fallo.
                if hilo.mensajes.isEmpty, hilo.vieneDe == nil { hilo.loadError = "Esta conversación está vacía o ya no existe." }
                return
            }
            // ⚠️ Si el SERVIDOR dice que el último turno ya acabó, el turno local es un
            // fantasma: la app se durmió a media respuesta y nadie lo cerró. Con él vivo,
            // lo de abajo QUITABA la respuesta de verdad para conservar la burbuja local
            // vacía —y al abrir el push se veía «Sigo con esto» para siempre, con la
            // respuesta sin cargar hasta cerrar la app—. Se cierra el local primero.
            let ultimo = await cliente.lastTurn(de: sid)
            if stale() { return }
            // ⚠️ Mientras el mensaje sale, el último turno del servidor es el ANTERIOR (ya
            // cerrado), no el nuestro: soltarlo aquí mataba la subida de la nota de voz.
            if hilo.turno != nil, !hilo.isSending, let u = ultimo, !["running", "queued"].contains(u.estado) {
                EasyBitsClient.diag("[hilo] \(sid): el servidor ya cerró el turno (\(u.estado)); suelto el local")
                hilo.enVuelo?.cancel(); hilo.enVuelo = nil
                hilo.interrumpido = false
                hilo.mensajes.removeAll { $0.kind == .typing }
                cerrarTurno(canal, hilo)
            }
            // ⚠️ TU mensaje del turno en curso también se conserva. Esta copia del servidor pudo
            // pedirse ANTES de que mandaras (al abrir la app se traen todos los hilos) y llegar
            // después: sustituir el hilo con ella borraba tu petición recién enviada mientras el
            // indicador de «trabajando» seguía (bliss, 7-oct). Si el servidor ya la trae (mismo
            // texto entre sus últimos mensajes), gana la suya; si no, la tuya se queda.
            var mine: Message?
            if hilo.turno != nil || hilo.isSending, let a = hilo.anclaArriba,
               let m = hilo.mensajes.first(where: { $0.id == a }), case .user(let text, _, _) = m.kind {
                let alreadyThere = mensajes.suffix(6).contains { msg in
                    if case .user(let t, _, _) = msg.kind { return t == text } else { return false }
                }
                if !alreadyThere { mine = m }
            }
            let vivas = hilo.mensajes.filter { $0.id.hasPrefix("turno-") && hilo.turno != nil }
            if !vivas.isEmpty, mensajes.last?.esDelAgente == true,
               case .agent = mensajes.last!.kind {
                mensajes.removeLast()
            }
            // Los mismos mensajes conservan su id local (ver `conservarIDs`). Las vivas se
            // quedan fuera del emparejado: vuelven tal cual, con el suyo.
            let idsVivas = Set(vivas.map(\.id))
            mensajes = Self.conservarIDs(mensajes, de: hilo.mensajes.filter { !idsVivas.contains($0.id) })
            if let mine, !mensajes.contains(where: { $0.id == mine.id }) {
                EasyBitsClient.diag("[hilo] \(sid): la copia del servidor no trae tu mensaje en curso; lo conservo")
                mensajes.append(mine)
            }
            mensajes.append(contentsOf: vivas)
            EasyBitsClient.diag("[hilo] \(sid): el servidor trae \(mensajes.count) mensajes (había \(hilo.mensajes.count))")
            hilo.mensajes = mensajes
            hilo.fallo = nil
            // El título se FIJA la primera vez que se ve el hilo: el servidor manda sólo
            // la cola (`tail`), y sacarlo cada vez del «primer mensaje» de esa cola lo
            // hacía cambiar conforme la conversación crecía.
            if let primero = mensajes.first(where: { if case .user = $0.kind { return true } else { return false } }),
               case .user(let t, _, _) = primero.kind {
                titulos.anotarSiFalta(canal.cuenta.id, sid, desde: t)
            }
            aplicarUltimoTurno(ultimo, a: hilo, de: canal)
            guardarHilos(canal)
        } catch {
            EasyBitsClient.diag("[hilo] no pude traer \(sid): \(error)")
            if hilo.mensajes.isEmpty { hilo.loadError = "No pude traer la conversación." }
            // Un 404 no es «sin red»: el hilo ya no existe o ya no es tuyo (agente
            // compartido: cada quien ve sólo sus hilos). Se cierra en vez de dejar el
            // caché abierto como si nada.
            if case ACPClient.Fallo.remoto(let m) = error, m.contains("ya no existe"), hilo.turno == nil {
                cache.olvidarAbierta(sid, de: canal.cuenta.id)
                withAnimation(Self.alBorrar) {
                    canal.cerrar(hilo)
                    if canal.threads.isEmpty { canal.abrir() }
                }
                guardarHilos(canal)
            }
        }
    }

    // MARK: - Borrar

    /// Lo último que falló al borrar algo. Lo pinta quien lo pidió y lo limpia al leerlo.
    var falloAlBorrar: String?

    /// Borra una entrega. Es LOCAL: no hay nada que se pueda quedar huérfano.
    ///
    /// ⚠️ Se quita también de las conversaciones. La entrega viaja DENTRO del mensaje
    /// guardado (`MensajeGuardado.entrega`), así que borrarla sólo del almacén la haría
    /// reaparecer en cuanto se recargara el hilo.
    func borrarEntrega(_ id: String) {
        // ⚠️ Dentro de `withAnimation`, como el resto de los borrados. Una fila que
        // desaparece de golpe no se lee como "se borró": se lee como un parpadeo, y deja
        // dudando de si el toque hizo lo que pedías. La transición la ponen las vistas.
        withAnimation(Self.alBorrar) {
            deliveries.olvidar(id)
            for canal in channels.values {
                for hilo in canal.threads {
                    hilo.mensajes.removeAll { $0.id == "entrega-\(id)" }
                }
            }
        }
        for canal in channels.values { guardarHilos(canal) }
    }

    /// Cómo se va lo que se borra. Un poco más lento que un toque normal: es una acción
    /// irreversible y merece verse salir.
    static let alBorrar: Animation = .spring(response: 0.34, dampingFraction: 0.86)

    /// Borra un archivo del almacenamiento de la cuenta.
    ///
    /// ⚠️ Devuelve `false` si NO se borró allá, y entonces quien llama **no debe** quitarlo
    /// de la lista: dejar la fila fuera y el objeto dentro es exactamente el huérfano que
    /// esto viene a evitar.
    @discardableResult
    func borrarArchivo(_ id: String) async -> Bool {
        switch await GhostyAPI.borrarArchivo(id) {
        case .hecho:
            withAnimation(Self.alBorrar) { archivos.removeAll { $0.id == id } }
            CacheDeImagenes.olvidar(id)
            await cargarAlmacenamiento()
            falloAlBorrar = nil
            return true
        case .sinSoporte:
            falloAlBorrar = "Tu servidor todavía no sabe borrar archivos. No se tocó nada."
            return false
        case .fallo(let motivo):
            falloAlBorrar = motivo
            return false
        }
    }

    /// Borra una conversación de la CAJA y de aquí.
    ///
    /// Si la caja no puede, se cierra en la app igual pero se dice que allá sigue: callarlo
    /// haría creer que se borró de todas partes.
    func borrarConversacion(_ hilo: ChatThread) async {
        // ⚠️ El canal DUEÑO de esta conversación, no el que esté seleccionado. Con
        // `canalActivo` bastaba con estar mirando a otro agente para que borrar una fila
        // de la lista no hiciera nada —o peor, tocara el canal equivocado—. La lista
        // enseña a todos los agentes a la vez, así que el activo no dice nada de la fila.
        guard let canal = canalDe(hilo) else { return }
        // En demo no hay caja: se cierra aquí y ya. Sin esto el borrado se quedaba
        // esperando a una red que no existe.
        let sid = DemoData.encendido ? nil : hilo.sesionID
        if let sid {
            do {
                let cliente = try await asegurarSocket(canal)
                try await cliente.borrarSesion(sid)
                falloAlBorrar = nil
            } catch {
                falloAlBorrar = "La cerré aquí, pero sigue guardada en tu agente."
            }
            titulos.olvidar(canal.cuenta.id, sid)
            withAnimation(Self.alBorrar) { canal.remoteSessions.removeAll { $0.id == sid } }
            cache.guardarLista(canal.remoteSessions, de: canal.cuenta.id)
        }
        cerrarHilo(hilo)
    }

    /// Le pone nombre a una conversación, aquí y en gs.
    ///
    /// ⚠️ Existe porque el bautizo automático toma el PRIMER mensaje tal cual, y si ese
    /// mensaje fue «haz mi lista del súper» pues bien, pero media lista salía como
    /// «[CONVERSACIÓN PREVIA…» o «hola». Adivinar en cuál estaba la lista del súper no
    /// es una opción: el nombre lo pone la persona.
    ///
    /// Primero se pinta (el título es local desde antes de que exista el PATCH) y luego
    /// se manda; si gs no puede, se dice y el nombre se queda aquí igual.
    func renombrar(_ sesionID: String, de agenteID: String, a titulo: String) async {
        let t = titulo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let canal = channels[agenteID] else { return }
        titulos.anotar(agenteID, sesionID, titulo: t)
        if let i = canal.remoteSessions.firstIndex(where: { $0.id == sesionID }) {
            var s = canal.remoteSessions[i]; s.title = t; canal.remoteSessions[i] = s
            cache.guardarLista(canal.remoteSessions, de: agenteID)
        }
        guard !DemoData.encendido else { return }
        do {
            let cliente = try await asegurarSocket(canal)
            try await cliente.renombrarSesion(sesionID, titulo: t)
            falloAlBorrar = nil
        } catch {
            falloAlBorrar = "Le puse el nombre aquí, pero tu agente no lo guardó."
        }
    }

    /// Borra una conversación guardada que no está abierta aquí.
    func borrarGuardada(_ sesion: ACPClient.Session, de agenteID: String) async {
        guard let canal = channels[agenteID] else { return }
        guard !DemoData.encendido else {
            canal.remoteSessions.removeAll { $0.id == sesion.id }
            return
        }
        do {
            let cliente = try await asegurarSocket(canal)
            try await cliente.borrarSesion(sesion.id)
            falloAlBorrar = nil
        } catch {
            falloAlBorrar = "Tu agente no pudo borrarla. Sigue ahí."
            return
        }
        titulos.olvidar(agenteID, sesion.id)
        withAnimation(Self.alBorrar) { canal.remoteSessions.removeAll { $0.id == sesion.id } }
        cache.guardarLista(canal.remoteSessions, de: canal.cuenta.id)
    }

    /// Cierra una conversación de la app. No la borra de la caja.
    /// De qué agente es esta conversación. Ver el aviso de `borrarConversacion`.
    private func canalDe(_ hilo: ChatThread) -> AgentChannel? {
        channels.values.first { c in c.threads.contains { $0.clave == hilo.clave } }
    }

    func cerrarHilo(_ hilo: ChatThread) {
        guard let canal = canalDe(hilo) else { return }
        if let sid = hilo.sesionID { Task { await canal.acp?.cancelar(sid) } }
        // Y se olvida del disco: sin esto vuelve sola la próxima vez que se lea el caché.
        if let sid = hilo.sesionID { cache.olvidarAbierta(sid, de: canal.cuenta.id) }
        withAnimation(Self.alBorrar) {
            canal.cerrar(hilo)
            if canal.threads.isEmpty { canal.abrir() }
        }
        guardarHilos(canal)
    }

    /// Cambia entre aprobar solo y pedir permiso.
    func fijarModo(_ modo: String) async {
        guard let canal = canalActivo, let hilo = canal.hilo, let sid = hilo.sesionID else { return }
        do {
            let cliente = try await asegurarSocket(canal)
            try await cliente.fijarModo(modo, sessionID: sid)
            hilo.modo = modo
        } catch {
            EasyBitsClient.diag("no pude fijar el modo: \(error)")
        }
    }

    var modoActual: String { hiloActivo?.modo ?? "auto" }

    func quitarAgente(_ id: String) {
        Credentials.quitar(id)
        channels[id]?.soltar()
        channels[id] = nil
        cache.olvidar(id)
        Task { await cargar() }
    }

    // MARK: - Hilos de la caja (WebSocket ACP)

    /// El WebSocket convive con el HTTP en vez de reemplazarlo: el turno sigue yendo
    /// por HTTP porque ése **despierta la caja**, y esto sirve para lo que HTTP no
    /// puede — listar y cargar hilos.
    /// Asegura socket abierto. Si la caja está dormida el WebSocket falla, así que se
    /// la despierta con un turno HTTP mínimo —lo único que sabe despertarla— y se
    /// reintenta.
    private func asegurarSocket(_ canal: AgentChannel) async throws -> any TransporteDeAgente {
        if let c = canal.acp, canal.infoDeLaCaja != nil { return c }
        // ⚠️ COALESCIDO. Con varias conversaciones, dos hilos arrancando a la vez entraban
        // aquí a la vez y creaban DOS `ACPClient` para el mismo agente: el segundo pisaba
        // al primero y el primero se quedaba con su socket abierto y sin dueño. Ésa es la
        // acumulación de sockets, y es la razón por la que esto se comparte.
        if let enVuelo = canal.abriendoSocket { return try await enVuelo.value }
        let tarea = Task<any TransporteDeAgente, Error> { try await self.abrirSocket(canal) }
        canal.abriendoSocket = tarea
        defer { canal.abriendoSocket = nil }
        return try await tarea.value
    }

    /// Por dónde se habla con los agentes: SIEMPRE gs (HTTP+SSE). El WebSocket directo
    /// a la caja ya no se elige nunca; ver CLAUDE.md, «el turno es del servidor».
    private func abrirSocket(_ canal: AgentChannel) async throws -> any TransporteDeAgente {
        let cuenta = canal.cuenta
        // El anterior se cierra: reemplazarlo a secas dejaba su socket y su lector vivos.
        //
        // ⚠️ Salvo que tenga TURNOS EN VUELO. `cerrar()` termina sus flujos, así que
        // cerrarlo aquí mataba la respuesta que estaba llegando por él — y el turno moría
        // sin decir nada, que es como se veía «mandé tres mensajes y no contestó ninguno».
        // Se suelta la referencia y el cliente se apaga solo cuando acaben sus turnos.
        if let viejo = canal.acp {
            if await viejo.turnosVivos > 0 {
                EasyBitsClient.diag("[acp] socket viejo con turnos vivos: lo dejo terminar")
            } else {
                await viejo.cerrar()
            }
            canal.acp = nil
        }
        // Levantar una caja dormida tarda segundos. Sin decirlo, la app se siente colgada.
        canal.despertando = true
        defer { canal.despertando = false }
        // ⚠️ Un solo transporte. Aquí se elegía entre el WebSocket a la caja y gs, con
        // un rescate por `/revive` para despertar cajas dormidas. Todo eso era del camino
        // viejo: gs aprovisiona y despierta la caja él mismo.
        let gs = ClienteGS(agentID: cuenta.id)
        let c: any TransporteDeAgente = gs
        canal.infoDeLaCaja = try await c.conectar()
        canal.acp = c
        await c.alPedirPermiso { [weak self, weak canal] p in
            Task { @MainActor in
                guard let canal else { return }
                self?.recibirPermiso(p, en: canal)
            }
        }
        // Y cuando el pedido deja de esperar —lo contestaste tú desde otro sitio, o se
        // acabó el plazo— la tarjeta se retira sola. Una que sigue pidiendo permiso por
        // algo ya resuelto no se puede quitar de ninguna manera.
        // ⚠️ El estado de una conversación lo dice el SERVIDOR, no lo deducimos. Que la
        // app lo infiriera —de si quedaba un turno local, de si el hilo estaba marcado
        // como interrumpido— es lo que ponía «Sigue trabajando…» encima de una
        // conversación en reposo y sin respuesta.
        await c.alCambiarEstado { [weak self, weak canal] sesion, fase in
            Task { @MainActor in
                guard let self, let canal, let hilo = canal.hilo(sesion: sesion) else { return }
                switch fase {
                case "reposo":
                    // Un «reposo» mientras tu mensaje sale es del turno ANTERIOR.
                    guard !hilo.isSending else { return }
                    // ⚠️ Si aquí creíamos que había trabajo (turno local o cartel de «Sigo con
                    // esto»), el turno acabó sin que su `done` nos llegara: el flujo se murió a
                    // media respuesta. Apagar el estado no basta —la burbuja se quedaba con los
                    // pasos a medias y la herramienta girando, sin la respuesta final que ya
                    // estaba guardada en gs (Brenda, 2026-09-30: 22 min así)—. Se trae el hilo.
                    let creiaTrabajo = hilo.turno != nil || hilo.interrumpido
                    hilo.interrumpido = false
                    hilo.turno = nil
                    hilo.cronometro?.cancel(); hilo.cronometro = nil
                    hilo.inicio = nil
                    if creiaTrabajo, !hilo.isSending {
                        EasyBitsClient.diag("[hilo] \(sesion): reposo con trabajo local; traigo la respuesta")
                        Task { await self.traerLaConversacion(hilo, de: canal) }
                    }
                case "waking":
                    hilo.turno?.detail = "Despertando…"
                default:
                    hilo.interrumpido = false
                    if hilo.turno == nil {
                        self.arrancarCronometro(hilo, titulo: hilo.prompt.isEmpty ? "lo de antes" : hilo.prompt)
                    }
                }
                self.refrescarEstado(canal)
            }
        }
        // Que la espera se DIGA. Un reloj corriendo sin explicar a qué espera se lee como
        // que la app se colgó, y es justo cuando más falta hace entender qué pasa.
        await c.alHacerCola { [weak canal] cuantas in
            Task { @MainActor in
                guard let canal, let hilo = canal.hilo else { return }
                hilo.turno?.detail = cuantas == 1
                    ? "Esperando turno · 1 por delante"
                    : "Esperando turno · \(cuantas) por delante"
            }
        }
        if let gs = c as? ClienteGS {
            await gs.alCortarseRun { [weak canal] sesion, run, razon in
                Task { @MainActor in
                    guard let hilo = canal?.hilo(sesion: sesion) else { return }
                    hilo.cortado = run.map { ($0, razon) }
                }
            }
        }
        await c.alConocerCapacidades { [weak canal] steer in
            Task { @MainActor in canal?.puedeSteer = steer }
        }
        await c.alResolverPermiso { [weak self, weak canal] id in
            Task { @MainActor in
                guard let canal else { return }
                self?.retirarPermiso(id, en: canal)
            }
        }
        // Si el socket se cae, el canal deja de darlo por bueno. Sin esto un corte de red
        // mataba todas las conversaciones del agente y ninguna se recuperaba sola.
        await c.alPerderse { [weak canal] in
            Task { @MainActor in
                canal?.acp = nil
                canal?.infoDeLaCaja = nil
            }
        }
        return c
    }

    /// Devuelve el hilo activo, creándolo si hace falta.
    ///
    /// ⚠️ Esto existe porque **al abrir la app no había ninguna sesión**, así que el
    /// primer turno se iba por HTTP — y por HTTP EasyBits siempre habla con la única
    /// sesión ACP del agente, o sea que caía en el hilo viejo. Sin sesión no se manda
    /// nada por HTTP.
    /// La sesión de esta conversación, creándola si todavía no tiene.
    ///
    /// ⚠️ Aquí se rehidrataba con un `session/load` ANTES DE CADA TURNO, porque la caja
    /// perdía la sesión al reconectar y el agente empezaba en blanco. La sesión ahora es
    /// del servidor: sobra la ida y vuelta, y con ella el parche.
    private func asegurarHilo(_ canal: AgentChannel, _ hilo: ChatThread) async throws -> String {
        if let sid = hilo.sesionID { return sid }
        if let enVuelo = hilo.creando { return try await enVuelo.value }

        let tarea = Task<String, Error> {
            let cliente = try await asegurarSocket(canal)
            let (id, modos) = try await cliente.nuevaSesion(cwd: "/data/work")
            EasyBitsClient.diag("[hilo] sesión NUEVA \(id)")
            hilo.sesionID = id
            ChatsFavoritos.compartido.migrar(de: ChatsFavoritos.llave(hilo.agenteID, hilo.clave),
                                             a: ChatsFavoritos.llave(hilo.agenteID, id))
            hilo.modo = modos?.actual ?? "auto"
            return id
        }
        hilo.creando = tarea
        defer { hilo.creando = nil }
        return try await tarea.value
    }

    /// El agente pidió permiso. El turno está detenido hasta que se conteste.
    /// Quita la tarjeta de un permiso que ya no espera respuesta.
    private func retirarPermiso(_ id: String, en canal: AgentChannel) {
        for hilo in canal.threads where hilo.permisoACP?.id == id || hilo.pendingPermission?.id == id {
            hilo.permisoACP = nil
            hilo.pendingPermission = nil
        }
        refrescarEstado(canal)
    }

    private func recibirPermiso(_ p: ACPClient.Permiso, en canal: AgentChannel) {
        // Gancho de desarrollo: contesta solo. El simulador no acepta toques por script,
        // así que sin esto el camino de RESPUESTA del permiso —que es donde el turno se
        // reanuda o se queda detenido diez minutos— no se puede ejercitar sin una persona.
        #if DEBUG
        if Gancho.valor("GHOSTY_AUTO_PERMISO") == "1" {
            EasyBitsClient.diag("[permiso] llegó \(p.titulo); contesto solo (gancho de dev)")
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let cliente = canal.acp else { return }
                let opcion = Self.elegirOpcion(.allowOnce, entre: p.opciones)
                try? await cliente.responderPermiso(p.id, opcion: opcion)
                EasyBitsClient.diag("[permiso] contestado con \(opcion)")
            }
        }
        #endif
        // ⚠️ Al hilo que lo pidió. `Permiso` trae su `sessionID` desde siempre y se
        // ignoraba: con dos turnos a la vez, el segundo permiso pisaba al primero y ese
        // turno se quedaba detenido en la caja para siempre, sin nada en pantalla.
        //
        // Si viene sin hilo, se le da al único que esté trabajando; con varios NO se
        // adivina: se deja en el que miras, que es donde alguien lo va a ver.
        let hilo = canal.hilo(sesion: p.sessionID)
            ?? (canal.enCurso.count == 1 ? canal.enCurso.first : nil)
            ?? canal.hilo
        guard let hilo else { return }
        hilo.permisoACP = p
        refrescarEstado(canal)
        // El más urgente de los dos avisos: este turno está DETENIDO hasta que contestes.
        // ⚠️ La condición es por HILO, no por agente: con tres conversaciones del agente
        // que estás mirando, dos podían pedirte permiso y no avisarte de ninguna.
        // Misma regla que el aviso de fin: con push registrado, el local sólo con la app
        // delante — si no, llegarían dos por lo mismo.
        // ⚠️ Y si el servidor puede avisar, el local NO sale nunca: el push del servidor
        // también llega con la app delante (`willPresent` lo deja pasar como banner si
        // no es la conversación que miras), así que «local con la app delante» era la
        // receta exacta para ver dos avisos por el mismo hecho.
        if hilo.clave != hiloActivo?.clave, !Avisos.hayPush {
            Avisos.avisar(titulo: "\(canal.cuenta.name) espera tu permiso",
                          cuerpo: "¿Dejas que use \(p.titulo)?",
                          agentID: canal.cuenta.id, sesion: hilo.sesionID, sonido: .gota)
            sinVer.insert(canal.cuenta.id)
        }
        hilo.pendingPermission = PermissionRequest(
            id: "\(p.id)",
            kind: .publish,
            agentName: canal.cuenta.name,
            question: "¿Puedo usar \(p.titulo)?",
            detail: "Eso ya no se puede deshacer, por eso te pregunto. Me espero a que me digas.",
            attachment: nil,
            preview: p.preview,
            // gs no ofrece «no me vuelvas a preguntar» en pagos ni borrados; sin opciones (socket
            // viejo) se queda como estaba.
            allowsAlways: p.opciones.isEmpty || p.opciones.contains { $0.tipo.lowercased().contains("always") })
    }

    /// Los archivos de un hilo: los que vinieron con el historial (`?archivos=1`, un viaje
    /// menos) o, si el servidor no los mandó, pedidos aparte a `/me/files`.
    private func archivosDeHilo(_ cliente: any TransporteDeAgente, sesion: String, agente: String) async -> [String: GhostyAPI.ArchivoDeSesion] {
        if let gs = cliente as? ClienteGS, let datos = await gs.tomarArchivos(de: sesion),
           let mapa = GhostyAPI.archivosDe(sesion: sesion, agente: agente, datos: datos) {
            return mapa
        }
        return await GhostyAPI.archivosDe(sesion: sesion, agente: agente)
    }

    func cargarHilos() async {
        guard !DemoData.encendido else { return }
        guard let canal = canalActivo, canal.estadoHilos != .cargando else { return }
        // ⚠️ Con lista cacheada NO se enseña el spinner: ya hay algo bueno en pantalla y
        // taparlo con "preguntándole a tu agente…" es empeorarlo a propósito. Se refresca
        // por detrás y se sustituye al llegar.
        let hayCache = !canal.remoteSessions.isEmpty
        if !hayCache { canal.estadoHilos = .cargando }

        do {
            let cliente = try await asegurarSocket(canal)
            canal.remoteSessions = try await cliente.sesiones()
            canal.estadoHilos = .listo
            cache.guardarLista(canal.remoteSessions, de: canal.cuenta.id)
        } catch {
            // ⚠️ El socket se suelta ANTES de decidir si el fallo se enseña o no. Estaba
            // sólo en la rama sin caché, y por eso con caché el canal se quedaba pegado a
            // un socket muerto: `asegurarSocket` lo da por bueno mientras `infoDeLaCaja`
            // no sea nil, así que ya no reintentaba la reconexión nunca.
            canal.acp = nil; canal.infoDeLaCaja = nil
            // Un fallo de red con lista cacheada se traga: lo que hay sigue siendo cierto,
            // y cambiarlo por una pantalla de error borraría información buena.
            if hayCache { canal.estadoHilos = .listo; return }
            canal.estadoHilos = .fallo(error.localizedDescription)
        }
    }

    /// Abre un hilo de la caja en la conversación. Lo que se pinta es el replay que
    /// manda `session/load`, no algo guardado aquí.
    func abrirHilo(_ sesion: ACPClient.Session) async {
        guard let canal = canalActivo else { return }
        // En demo no hay caja: se abre el hilo y ya. Sin esto la pantalla se llenaba de
        // "bad response from the server" y no se podía revisar nada.
        if DemoData.encendido { _ = canal.abrir(sesion.id); return }
        // ⚠️ Lo primero: si ese hilo YA está abierto en la app, sólo se mira. No se
        // recarga y no se toca nada. Aquí estaba el fallo grave: se pisaba la
        // conversación activa aunque estuviera contestando, y su respuesta seguía
        // escribiéndose en el array que ahora enseñaba OTRA conversación.
        if let ya = canal.hilo(sesion: sesion.id) {
            canal.activa = ya.clave
            // Y si está contestando, ni se le ocurra recargarlo: el replay entra por el
            // mismo `session/update` que el streaming y le metería la conversación
            // entera dentro del turno en curso.
            guard !ya.trabajando else { return }
        }
        let hilo = canal.abrir(sesion.id)
        // Lo guardado se pinta YA y el replay lo sustituye cuando llegue. Manda el
        // replay: un caché que gana sobre la caja es un caché que miente.
        if hilo.mensajes.isEmpty, let guardado = cache.abierto(canal.cuenta.id, sesion: sesion.id) {
            hilo.mensajes = guardado
        }
        canal.podar()
        // Con qué conversación empezamos. Si crece mientras carga es que la persona
        // escribió, y entonces el replay ya no puede pisarla.
        let antes = hilo.mensajes.count
        do {
            let cliente = try await asegurarSocket(canal)
            guard let replay = try await cliente.cargar(sesion.id, cwd: sesion.cwd) else { return }
            // Y engancharse a lo que esté pasando ahí ahora mismo: abrir una conversación
            // con un turno vivo tiene que enseñar lo que el agente está escribiendo, no
            // sólo lo que había cuando te fuiste.
            defer { engancharse(hilo, de: canal) }
            // Los archivos que se subieron EN esta conversación. Es lo que devuelve a la
            // vida sus adjuntos: el replay de ACP trae sólo texto. Best-effort — si no
            // contesta, el hilo se abre igual y los adjuntos salen nombrados.
            let archivos = await archivosDeHilo(cliente, sesion: sesion.id, agente: canal.cuenta.id)
            var mensajes = ReplayToMessages.convertir(replay, archivos: archivos)
            // ⚠️ Las entregas se vuelven a coser AQUÍ. El replay de la caja no las trae
            // —el relé las empuja en vivo y no las guarda—, así que sin esto la foto que
            // te entregó el agente desaparecía del hilo al reabrirlo: seguía en
            // Artefactos, pero la conversación se quedaba con el texto solo.
            for e in deliveries.forSession(sesion.id, agent: canal.cuenta.id) where !mensajes.contains(where: { $0.id == "entrega-\(e.id)" }) && !Self.isShadowed(e, by: archivos) && !Self.leftOutByServer(e, archivos: archivos) {
                mensajes.append(Message(id: "entrega-\(e.id)", kind: .entrega(e)))
            }
            // ⚠️⚠️ Tres motivos para NO pisar lo que hay, y los tres pasaron:
            //
            // 1. El turno arrancó mientras cargábamos. Alguien escribió en el segundo que
            //    tardó el replay y pisarlo le borraría su mensaje.
            // 2. La conversación creció por cualquier otra vía.
            // 3. **El replay volvió VACÍO.** Un `session/load` que no devuelve nada
            //    significa que la caja no nos dio el hilo, NO que el hilo esté vacío.
            //    Creerlo a ciegas borraba la conversación entera —memoria y disco— y te
            //    dejaba mirando un chat en blanco. Es el peor fallo que ha tenido esto.
            guard !hilo.trabajando, hilo.mensajes.count <= antes else { return }
            guard !mensajes.isEmpty || hilo.mensajes.isEmpty else {
                EasyBitsClient.diag("⚠️ session/load de \(sesion.id) volvió vacío — se conserva lo que había")
                return
            }
            hilo.mensajes = Self.conservarIDs(mensajes, de: hilo.mensajes)
            hilo.sospechoso = false
            // El título sale del primer mensaje del hilo, que es lo que hacen
            // ChatGPT, Claude y la propia interfaz de goose. Sale gratis: el replay
            // ya está aquí.
            if let primero = mensajes.first(where: { if case .user = $0.kind { return true } else { return false } }),
               case .user(let t, _, _) = primero.kind {
                titulos.anotarSiFalta(canal.cuenta.id, sesion.id, desde: t)
            }
            guardarHilos(canal)
        } catch {
            canal.estadoHilos = .fallo(error.localizedDescription)
        }
    }

    /// Vuelca a disco las conversaciones abiertas de un agente.
    private func guardarHilos(_ canal: AgentChannel) {
        // Una conversación nueva recibe su `sesionID` después de volverse la activa: aquí
        // ya lo tiene.
        canal.recordarActiva()
        // Lo que miras y lo que trabaja o espera un permiso no se recorta nunca.
        let protected = Set(canal.threads.compactMap { h -> String? in
            guard let sid = h.sesionID else { return nil }
            return h.clave == canal.activa || h.turno != nil || h.pendingPermission != nil ? sid : nil
        })
        cache.guardarAbiertos(canal.threads.compactMap { h in
            guard let sid = h.sesionID, !h.mensajes.isEmpty else { return nil }
            return (sid, h.mensajes)
        }, de: canal.cuenta.id, protected: protected)
    }

    /// Guarda YA la conversación que se está mirando.
    ///
    /// ⚠️ Antes sólo se guardaba al cerrar el turno, así que lo que escribías vivía sólo
    /// en memoria hasta que el agente terminara. Cualquier tropiezo entre medias —y hubo
    /// uno que vaciaba el hilo— se llevaba tu mensaje sin dejar copia.
    private func guardarYa(_ canal: AgentChannel) { guardarHilos(canal) }

    /// El estado de un agente, calculado de sus conversaciones.
    ///
    /// ⚠️ Se pregunta AQUÍ y no se lee de `agents[i].status`, porque un valor guardado se
    /// desincroniza: en la demo la mascota decía "En reposo" con un turno corriendo
    /// delante. Lo que no se guarda no puede contradecir a lo que pasa.
    func estado(de agentID: String) -> AgentStatus {
        guard let canal = channels[agentID] else { return .idle(since: "listo") }
        // Gana sobre cualquier trabajo, aquí o allá: es lo único que está DETENIDO
        // esperándote. Incluye el permiso que se pidió desde otra superficie.
        if !canal.esperandoPermiso.isEmpty || !canal.permisoRemoto.isEmpty { return .awaitingApproval }
        if let vivo = canal.enCurso.last {
            return .working(task: vivo.turno?.detail ?? "Trabajando…")
        }
        // Trabajo que NO empezó en este teléfono (la Mac, la web). Va antes de
        // «interrumpido» porque esto lo CONFIRMA el servidor y aquello lo infiere el
        // teléfono; entre los dos, gana el que sabe.
        //
        // ⚠️ No se nombra el dispositivo: gs manda `canal: "chat"` para la web, la Mac y
        // el teléfono, así que «desde tu Mac» sería inventado. Lo que sí es verificable
        // es que hay otra conversación con turno vivo que no estamos oyendo.
        let remotas = canal.trabajoRemoto.count
        if remotas > 0 {
            return .working(task: remotas == 1 ? "Trabajando en otra conversación…"
                                               : "Trabajando en \(remotas) conversaciones…")
        }
        // ⚠️ Un hilo INTERRUMPIDO no está en reposo. La cabecera decía «En reposo · listo»
        // justo encima del cartel que dice «tu agente sigue con esto»: dos frases que se
        // contradicen en la misma pantalla, y la de arriba es la que hace pensar que se
        // colgó. El turno local ya no existe —lo mató la suspensión— pero el trabajo sí.
        if canal.threads.contains(where: { $0.interrumpido }) {
            return .working(task: "Estoy en ello…")
        }
        return .idle(since: "listo")
    }

    /// El estado del agente SALE de sus hilos, nunca se asigna a mano.
    ///
    /// ⚠️ Se asignaba en `marcarTrabajando` y `cerrarTurno`, y con varias conversaciones
    /// eso miente: el primer turno que termina apagaba el estado del agente aunque los
    /// otros dos siguieran corriendo.
    private func refrescarEstado(_ canal: AgentChannel) {
        guard let i = agents.firstIndex(where: { $0.id == canal.cuenta.id }) else { return }
        // ⚠️ Se PREGUNTA a `estado(de:)` en vez de recalcular. Esto era una copia de aquella
        // función y la copia ya se quedó atrás una vez: le faltaba la rama de
        // «interrumpido», así que la cabecera y la lista decían cosas distintas del mismo
        // agente. Dos versiones de la misma regla se desincronizan siempre.
        agents[i].status = estado(de: canal.cuenta.id)
    }

    // MARK: - AgentStoring

    /// ⚠️ El del protocolo `AgentStoring`, explícito y no por valor por defecto: Swift NO
    /// da por cumplido un requisito con un parámetro que tiene default, y el error que da
    /// («no conforma») no menciona el método.
    func send(_ text: String) async { await send(text, adjuntos: []) }

    /// `a` es a QUÉ agente. Sin él, al que estás mirando.
    ///
    /// ⚠️ Existe para poder mandarle algo a otro agente **sin cambiar de conversación**,
    /// que es lo que hace la Flota. Antes cualquier turno iba forzosamente al canal activo,
    /// así que poner a dos a trabajar obligaba a ir y volver.
    func send(_ text: String, adjuntos: [Adjunto] = [], a agenteID: String? = nil) async {
        let limpio = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // `/clear` (o `/new`) es «conversación nueva», no un mensaje: al agente le llegaba
        // como texto. Mismo camino que el botón +. Otros `/algo` se mandan tal cual.
        if adjuntos.isEmpty, ["/clear", "/new"].contains(limpio.lowercased()) {
            nuevaConversacion()
            return
        }
        guard !limpio.isEmpty || !adjuntos.isEmpty,
              let canal = channels[agenteID ?? selectedAgentID] else { return }
        let cuenta = canal.cuenta
        // A qué conversación. Desde la flota se le manda a la que tuviera abierta; si no
        // tiene ninguna, se le abre una.
        // ⚠️ `canal.hilo` ya cae en la última si `activa` quedó colgada; abrir una nueva
        // aquí sólo pasa si el agente no tenía ninguna. Crear una a la ligera es lo que
        // hacía que un mensaje acabara en una conversación en blanco.
        let hilo = canal.hilo ?? canal.abrir()
        canal.activa = hilo.clave
        // Último uso AHORA, sin esperar a que el servidor lo diga en la próxima flota: la
        // lista de agentes se ordena por esto y el que acabas de usar sube al instante.
        if let i = agents.firstIndex(where: { $0.id == cuenta.id }) { agents[i].ultimaActividad = Date() }
        // ── Steer: el turno ya corre y le dices algo más ────────────────────────────
        // El mensaje ENTRA en el turno en vuelo en vez de cortarlo. No se toca
        // `hilo.enVuelo`, no se abre otro SSE y no nace otra burbuja: el stream que ya
        // está escribiendo sigue siendo el bueno.
        //
        // ⚠️ Sólo con texto: gs no steerea adjuntos (los excluye por diseño), y sólo si el
        // agente lo soporta —`puedeSteer`, del evento `caps`—. Quien no, corta y empieza
        // de nuevo, y eso lo pregunta el compositor antes de llegar aquí.
        if hilo.turno != nil, adjuntos.isEmpty, !limpio.isEmpty, canal.puedeSteer == true,
           let sid = hilo.sesionID {
            await steerear(limpio, hilo: hilo, canal: canal, sid: sid)
            return
        }
        // Un turno nuevo borra el fallo del anterior: lo que importa es cómo va ÉSTE.
        hilo.fallo = nil
        // Y la franja de «Continuar»: escribir otra cosa es seguir adelante.
        hilo.cortado = nil
        // Y manda sobre la recogida de lo anterior: si le vuelves a escribir, lo que sea
        // que estuviéramos rescatando ya no es lo que estás esperando.
        hilo.interrumpido = false
        // ⚠️ AQUÍ y sólo aquí: escribirle es lo que revive una conversación y la manda al
        // principio de la barra. Mirarla no la mueve — reordenar mientras eliges cambia
        // las fichas de sitio debajo del dedo.
        //
        // ⚠️ Y ANIMADO. Sin transacción, el chip salta de su sitio al principio de la fila
        // en un fotograma: se lee como que la conversación **desapareció**, no como que se
        // movió. Animado, se ve irse.
        withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
            hilo.tocado = Date()
        }
        // Mandarle a OTRO agente es dejarlo trabajando sin mirarlo: es justo el caso que
        // necesita el aviso, y el momento con contexto para pedirlo.
        if cuenta.id != selectedAgentID { Avisos.pedirPermisoSiHaceFalta() }

        // ⚠️ El tope se comprueba SOBRE LOS OTROS hilos: reenviar a uno que ya trabaja es
        // legítimo (lo cancela y manda de nuevo), abrir un cuarto turno no.
        let otros = canal.enCurso.filter { $0.clave != hilo.clave }.count
        if otros >= Self.topeDeTurnos {
            hilo.mensajes.append(Message(
                id: UUID().uuidString,
                kind: .agent(text: "⚠️ \(cuenta.name) ya tiene \(otros) conversaciones trabajando. "
                             + "Espera a que alguna termine, o detén una desde la Flota.",
                             tools: nil, trailing: nil)))
            return
        }

        // ⚠️ Sólo se cancela el turno de ESTE hilo. Cancelar el del canal cortaba las
        // otras conversaciones del mismo agente.
        //
        // ⚠️ Y se GUARDA para esperarlo: ACP admite un `session/prompt` por sesión a la
        // vez, y su `session/cancel` viaja por el mismo socket en otra tarea. Encadenar el
        // turno nuevo sin esperar dejaba la cancelación del viejo llegando DESPUÉS de que
        // el nuevo empezara — cancelándolo a él. Es lo que pasaba al mandar dos seguidos
        // sin esperar respuesta: el segundo contestaba «no tengo ningún encargo previo».
        // ⚠️ Un envío que todavía sube no se cancela: se espera a que llegue a gs. Cortarlo
        // aquí lo perdía entero (ver `ChatThread.isSending`); ya allá, soltar su oyente es inocuo.
        await waitUntilSent(hilo)
        let anterior = hilo.enVuelo
        anterior?.cancel()
        hilo.mensajes.removeAll { $0.kind == .typing }
        // ⚠️ Envuelto en `withAnimation` cuando hay voz: es lo que deja que la barra de
        // grabación y la burbuja se emparejen con `matchedGeometryEffect`. Sin transacción
        // animada, la barra desaparece y la burbuja aparece — dos hechos, no un movimiento.
        let conVoz = adjuntos.contains(where: \.esVoz)
        // El turno nace AQUÍ: viaja en el POST (idempotencia) y es la identidad de tu
        // mensaje optimista hasta que gs lo guarde con su `seq` (sync v2).
        let turnId = UUID().uuidString.lowercased()
        let mensaje = Message(id: UUID().uuidString, kind: .user(limpio, adjuntos: adjuntos), turnId: turnId)
        if conVoz {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) { hilo.mensajes.append(mensaje) }
        } else {
            hilo.mensajes.append(mensaje)
        }
        let idRespuesta = UUID().uuidString
        // Tu mensaje sube al tope y su respuesta nace debajo, donde estás mirando.
        // ⚠️ Antes esto lo decidía la vista mirando si el último mensaje era un `.typing`;
        // ese `.typing` lo borra la primera herramienta y nadie lo repone, así que al
        // volver de otra pestaña el aire ya no se podía reconstruir.
        hilo.anclaArriba = mensaje.id
        hilo.sendCount += 1
        hilo.sinHerramientas = true
        EasyBitsClient.diag("[envío] hilo=\(hilo.clave.prefix(8)) sesión=\(hilo.sesionID?.prefix(8) ?? "nueva") "
                            + "activa=\(canal.activa?.prefix(8) ?? "-") mensajes=\(hilo.mensajes.count) "
                            + "hilos=\(canal.threads.count)")
        // Lo que acabas de escribir va a disco YA, no al cerrar el turno.
        guardarYa(canal)

        refrescarEstado(canal)
        arrancarCronometro(hilo, titulo: primeraFrase(limpio))
        // ⚠️ Levantar una caja dormida tarda segundos —hay `/revive` y reintentos— y
        // hasta ahora eso eran tres puntitos mudos: la app se sentía colgada. Decirlo no
        // la hace más rápida, la hace honesta.
        if canal.acp == nil { hilo.turno?.detail = "Despertando…" }
        hilo.prompt = limpio
        // Hasta que exista la conversación en el servidor, el mensaje no vive en ningún
        // caché: se apunta aparte por si la app muere esperando. Ver `BorradorPendiente`.
        if hilo.sesionID == nil { BorradorPendiente.anotar(limpio, de: canal.cuenta.id) }
        hilo.uso = (0, 0)
        // ⚠️ El permiso se pide AL MANDAR, que es el momento en que la promesa tiene
        // sentido: «guarda el teléfono, te aviso». Antes sólo se pedía al cambiar de
        // agente teniendo otro trabajando —un caso raro— así que en la práctica no se
        // pedía nunca, y sin permiso no suena ningún aviso por muy bien que el servidor
        // los mande. Es idempotente: pregunta una vez en la vida de la app.
        Avisos.pedirPermisoSiHaceFalta()

        // ⚠️ Se cancela lo anterior ANTES de asignar. Si el hilo estaba enganchado a su
        // conversación —escuchando lo que pasara ahí— reemplazar la tarea sin cancelarla
        // deja DOS suscripciones al mismo sitio, y todo lo que llegue se pinta dos veces.
        // En el registro se ve como un `started` duplicado; en pantalla, como un agente
        // tartamudo.
        hilo.enVuelo?.cancel()
        // En demo no hay caja: se simula un turno con herramientas y texto en trozos,
        // que es lo que deja mirar el hilo mientras «trabaja» sin red.
        if DemoData.encendido {
            hilo.enVuelo = Task { [weak self] in
                guard let self else { return }
                await self.turnoDeDemo(canal, hilo, respuesta: idRespuesta)
            }
            return
        }
        hilo.envioFallo = false
        hilo.isSending = true
        hilo.enVuelo = Task { [weak self] in
            guard let self else { hilo.isSending = false; return }
            // Pase lo que pase, al acabar ya no sale nada: sin esto, un envío que muere por
            // un camino no previsto dejaría el hilo sin poder reengancharse nunca.
            defer { hilo.isSending = false }
            // El turno anterior tiene que estar MUERTO antes de hablarle a la misma sesión.
            await anterior?.value
            do {
                // El turno va SIEMPRE por el socket: es el único que respeta el hilo.
                // Por HTTP EasyBits habla con la única sesión ACP del agente, así que
                // cualquier turno por ahí acaba en la conversación equivocada.
                let sid = try await self.asegurarHilo(canal, hilo)
                BorradorPendiente.olvidar(de: canal.cuenta.id)
                self.titulos.anotarSiFalta(canal.cuenta.id, sid, desde: limpio)
                // Todo adjunto se sube a la cuenta; una imagen viaja ADEMÁS inline, y una
                // nota de voz se transcribe aquí.
                let conArchivos = try await self.subidos(adjuntos, sesion: sid, agente: canal.cuenta.id)
                // Cancelado antes de encargar = el servidor no sabe nada. No se sigue como
                // si nada: el `catch` lo dice y devuelve el mensaje al compositor.
                try Task.checkCancellation()
                // La transcripción va en el TEXTO del turno, delante de lo que escribiera
                // la persona: es lo que dijo, no un adjunto que haya que ir a buscar.
                let dicho = conArchivos.compactMap(\.transcripcion)
                    .map(BloqueDeAdjuntos.transcripcion)
                    .joined(separator: "\n\n")
                let conVoz = dicho.isEmpty ? limpio
                    : (limpio.isEmpty ? dicho : "\(dicho)\n\n\(limpio)")
                // La conversación previa ya NO viaja en el turno: el contexto es del servidor.
                // Medido el 2026-10-01 con ghosty-lite: con su proceso reiniciado entre dos
                // turnos, el agente recordó lo dicho en el primero. Los de pool los cubre gs
                // (`thread-memory.server.ts`). Mandarlo costaba tokens en cada mensaje y se
                // guardaba pegado al texto de la persona.
                await self.porSocket(canal, hilo, sid: sid, texto: conVoz,
                                     adjuntos: conArchivos, turnId: turnId,
                                     respuesta: idRespuesta)
            } catch {
                // Si el socket no se puede ni levantando la caja, se dice. Mandarlo
                // por HTTP en silencio lo metería en otro hilo, que es peor que fallar.
                // Un fallo aquí es "no llegó a salir": o no se pudo abrir la conversación,
                // o no se pudo subir un adjunto. En los dos casos el agente no vio nada, y
                // el compositor tiene que poder devolverle su trabajo a la persona.
                // Detenido por la persona (`detener` ya cerró el turno): no hay nada que decir.
                let wasCancelled = Task.isCancelled || error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                if wasCancelled && hilo.turno == nil { return }
                EasyBitsClient.diag("[envío] no llegó a salir\(wasCancelled ? " (cancelado)" : ""): \(error)")
                BorradorPendiente.olvidar(de: canal.cuenta.id) // el compositor lo recupera
                hilo.envioFallo = true
                hilo.fallo = "No llegó a salir"
                self.pintarRespuesta(hilo, id: idRespuesta,
                                     texto: wasCancelled ? "⚠️ Se cortó antes de llegar a tu agente. Vuelve a mandarlo."
                                                    : "⚠️ \(error.localizedDescription)")
                self.anotar(canal, hilo, chars: 0, como: .failed)
                self.cerrarTurno(canal, hilo)
            }
        }
        // Gancho de desarrollo: `GHOSTY_AL_DIA=6` corre `ponerseAlDia` a los 6 s del envío,
        // con el turno propio escribiendo. Es la carrera del arranque (abrir la app y mandar
        // el primer mensaje enseguida) hecha determinista: sin el arreglo del consumidor
        // reemplazado repetía la respuesta desde cero (el «vibrado» de la build 47).
        #if DEBUG
        if let s = Gancho.valor("GHOSTY_AL_DIA"), let seg = Int(s) {
            Task { [weak self, weak canal] in
                try? await Task.sleep(for: .seconds(seg))
                guard let self, let canal else { return }
                EasyBitsClient.diag("[dev] AL_DIA: ponerseAlDia con el turno escribiendo")
                self.ponerseAlDia(canal)
            }
        }
        #endif
        // Se vuelve cuando el mensaje ya está en gs o ya falló, no al lanzarlo: el
        // compositor mira `envioFallo` al volver para devolverte lo que no salió, y antes
        // lo miraba cuando todavía no se sabía nada.
        await waitUntilSent(hilo)
    }

    /// Espera a que el mensaje en camino llegue a gs (o falle). Ver `ChatThread.isSending`.
    private func waitUntilSent(_ hilo: ChatThread) async {
        while hilo.isSending, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    /// El turno por WebSocket.
    /// Sube lo que no es imagen y le antepone al turno una línea que NOMBRA cada archivo.
    ///
    /// ⚠️ Decírselo no es opcional: guardar la ruta sin mencionarla no entrega nada. Es la
    /// regla de la casa —«autodescubrible ≠ leída»— y aquí es literal, porque el agente no
    /// tiene forma de enterarse de que apareció un archivo en su disco.
    ///
    /// La ruta es la que sus propias skills ya nombran (`adjuntos/…`), así que sabe qué
    /// hacer con ella sin que se lo expliquemos.
    /// Sube los adjuntos al almacenamiento de la CUENTA y devuelve los que llegaron.
    ///
    /// ⚠️ Ya no van a la caja del agente. Un adjunto vivía sólo en `/data/work/adjuntos/`,
    /// y el janitor recicla esa caja a las 72 h dormida y la repone vacía: el archivo
    /// desaparecía sin que nada lo dijera, así que "vuelve a mirar la foto de ayer" no
    /// tenía respuesta. Ahora cuelga de la cuenta y el agente se lo baja cuando lo
    /// necesita — la caja sigue siendo desechable a propósito.
    ///
    /// ⚠️ Las imágenes se suben IGUAL que lo demás, aunque además viajen inline. Inline es
    /// lo único que deja al modelo VERLA; el archivo es lo que deja recortarla o medirla.
    /// Son complementarias, no alternativas.
    ///
    /// ⚠️ Un archivo que no sube NO tumba el turno: se manda igual y el prompt lo DICE
    /// (`BloqueDeAdjuntos.noEntregado`). Perder la pregunta entera por un adjunto es peor
    /// que contestar sin él, y callarlo es el fallo mudo de siempre.
    ///
    /// ⚠️ Salvo si la tarea está CANCELADA: eso no es un archivo que no subió, es un envío
    /// que ya nadie espera, y seguir mandaba el turno sin la nota (o no lo mandaba).
    /// Se relanza para que el envío diga «no llegó a salir».
    private func subidos(_ adjuntos: [Adjunto], sesion: String?, agente: String) async throws -> [Adjunto] {
        var salida: [Adjunto] = []
        for var a in adjuntos {
            // De «Mis archivos»: ya está en la cuenta y viaja por id. Nada que transcribir ni subir.
            if a.esDeBiblioteca { salida.append(a); continue }
            // La voz se transcribe AQUÍ, en la plataforma. Medido en Teams: pedírselo al
            // agente costaba 3 llamadas de shell para leer 4 segundos de voz.
            //
            // Best-effort: si whisper no contesta, el audio viaja igual y su línea del
            // bloque vuelve a decirle al agente cómo transcribirlo él. Perder la nota
            // entera por una transcripción sería mucho peor.
            if a.esVoz {
                a.transcripcion = await GhostyAPI.transcribir(a.datos, mime: a.mime)
            }
            try Task.checkCancellation()
            do {
                a.remoto = try await GhostyAPI.subir(a, sesion: sesion, agente: agente)
            } catch {
                try Task.checkCancellation()
                falloDeSubida = error.localizedDescription
                EasyBitsClient.diag("[adjunto] no subió \(a.nombre): \(error.localizedDescription)")
            }
            salida.append(a)
        }
        return salida
    }

    private func porSocket(_ canal: AgentChannel, _ hilo: ChatThread, sid: String,
                           texto: String, adjuntos: [Adjunto] = [], turnId: String,
                           respuesta: String) async {
        // ⚠️ Se PIDE el cliente, no se lee el que hubiera. Antes lo abría la
        // rehidratación previa al turno; al quitarla, `canal.acp` podía estar vacío y el
        // turno moría antes de salir con «se perdió la conexión» — con el agente intacto
        // al otro lado.
        let cliente: any TransporteDeAgente
        do {
            cliente = try await asegurarSocket(canal)
        } catch {
            pintarRespuesta(hilo, id: respuesta,
                            texto: "⚠️ No pude hablar con tu agente. Vuelve a intentarlo.")
            cerrarTurno(canal, hilo)
            return
        }
        await consumir(cliente.prompt(sessionID: sid, texto: texto, adjuntos: adjuntos, turnId: turnId),
                       canal, hilo, sid: sid, texto: texto, respuesta: respuesta)
        // Terminó el turno propio: se vuelve a vigilar el hilo, que gs puede abrir solo.
        if !Task.isCancelled { engancharse(hilo, de: canal) }
    }

    /// Vuelve a engancharse a un turno que sigue corriendo allá.
    ///
    /// ⚠️ Es lo que convierte «el turno es del servidor» en algo que se ve. Sin esto,
    /// volver a la app con trabajo en marcha enseña tu mensaje y ninguna respuesta: el
    /// agente estaba escribiendo y aquí no lo miraba nadie. Con el WebSocket no existía —
    /// allí no había turno al que volver—.
    func engancharse(_ hilo: ChatThread, de canal: AgentChannel, ponerseAlDia: Bool = false) {
        guard let sid = hilo.sesionID else { return }
        // ⚠️ Se engancha AUNQUE el hilo figure como trabajando. Antes no: y ése era el
        // caso que dejaba la conversación colgada para siempre —el flujo se moría al
        // bloquear el teléfono, el turno local seguía marcado como vivo, y el reenganche
        // se negaba a actuar justo cuando hacía falta—. Mientras tanto el agente
        // terminaba su trabajo del otro lado sin que nadie lo mirara.
        //
        // Es seguro porque soltar el flujo ya NO cancela el turno en el servidor.
        //
        // ⚠️ Salvo mientras el mensaje SALE (`ChatThread.isSending`): ahí `enVuelo` no es un
        // oyente, es el envío, y cancelarlo lo perdía sin que gs lo supiera nunca. No hace
        // falta reengancharse después: el envío se queda escuchando su propio turno.
        guard !hilo.isSending else {
            EasyBitsClient.diag("[envío] reenganche aplazado: el mensaje aún sube")
            return
        }
        hilo.enVuelo?.cancel()
        hilo.enVuelo = Task { [weak self] in
            guard let self else { return }
            // Espera creciente: 1, 2, 4 … 30 s. Sin esto, con gs caído (un deploy, por
            // ejemplo) la app reenganchaba en bucle cerrado —502, reenganche, 502— y
            // medido en el simulador: decenas de intentos por minuto contra un servidor
            // que está volviendo a levantarse.
            if hilo.reenganches > 0 {
                let espera = min(30, 1 << min(hilo.reenganches - 1, 5))
                try? await Task.sleep(for: .seconds(espera))
                if Task.isCancelled { return }
            }
            // ⚠️ Primero el hilo, después el directo. El backlog del SSE dura unos minutos
            // y vive en la memoria del servidor: para «me fui un rato» lo que hay que
            // hacer es PEDIR la conversación, no confiar en que el backlog siga ahí.
            if ponerseAlDia { await self.traerLaConversacion(hilo, de: canal) }
            guard let cliente = try? await self.asegurarSocket(canal),
                  let flujo = cliente.seguir(sessionID: sid) else { return }
            // ⚠️ El replay escribe en la burbuja que YA está en pantalla, no en una nueva.
            // Las herramientas llegan antes que el texto (y antes de saber el turno), así
            // que con una burbuja nueva cada vuelta del fondo dejaba otra copia de la lista
            // de herramientas: dos, tres. Una burbuja del agente sin texto al final del
            // hilo sólo puede ser el turno que sigue en curso.
            let enPantalla: String? = hilo.respuestaEnCursoID ?? {
                guard let m = hilo.mensajes.last, case .agent(let t, _, _) = m.kind,
                      t.isEmpty else { return nil }
                return m.id
            }()
            let respuesta = enPantalla ?? "resp-\(UUID().uuidString.prefix(8))"
            // El turno que el servidor ya dio por CERRADO. El SSE lo repite desde el
            // principio a quien se suscribe, y esa repetición no es trabajo en curso.
            let ultimo = await cliente.lastTurn(de: sid)
                ?? canal.remoteSessions.first(where: { $0.id == sid })?.lastTurn
            let cerrado = ultimo.flatMap { ["running", "queued"].contains($0.estado) ? nil : $0.turnId }
            await self.consumir(flujo, canal, hilo, sid: sid, texto: "", respuesta: respuesta,
                                enganchado: true, turnoCerrado: cerrado)
        }
    }

    /// El bucle que pinta lo que llega, venga de un turno recién mandado o de uno al que
    /// nos acabamos de enganchar. Es el mismo trabajo y por eso es la misma función: dos
    /// copias de esto se separan en cuanto una de las dos cambie.
    private func consumir(_ flujo: AsyncThrowingStream<ACPClient.Replay, Error>,
                          _ canal: AgentChannel, _ hilo: ChatThread, sid: String,
                          texto: String, respuesta: String,
                          enganchado: Bool = false, turnoCerrado: String? = nil) async {
        var respuesta = respuesta
        // De qué turno son los eventos que van llegando (lo dice el primer `chunk`).
        var turnoDelFlujo: String?
        var turnoCerrado = turnoCerrado
        var acumulado = ""
        var herramientas: [Herramienta] = []
        // Dónde arrancó cada herramienta dentro de `acumulado`: lo de antes es narración
        // («Reviso tus archivos.») y se pinta como pasos, no como respuesta. Ver `AgentNarration`.
        var narrationCuts: [Int] = []
        // El agente escribe, llama una herramienta y vuelve a escribir. Sin esto los dos
        // trozos quedaban pegados en el mismo párrafo («…ahora reviso.Listo, encontré…»),
        // que es lo que en la web y en la app de escritorio sí se separa.
        var separarTrasHerramienta = false
        // ⚠️ El SSE de gs REPITE el turno desde el principio a quien se suscribe, y a un
        // turno ya pintado se le vuelve a suscribir (al volver del fondo, al reengancharse).
        // Ese replay escribe en la MISMA burbuja `turno-<id>` empezando de cero: pintarlo
        // tal cual encogía la respuesta y la volvía a escribir —el «vibrado» que vio David
        // en la build 47—. Así que no se repinta la burbuja hasta que lo acumulado ALCANZA
        // lo que ya enseña; a partir de ahí crece normal. No se quita nada: sólo se difiere.
        var caughtUpWithShown = false
        func canRepaint() -> Bool {
            if caughtUpWithShown { return true }
            if let m = hilo.mensajes.first(where: { $0.id == respuesta }),
               case .agent(let shownText, let shownTools, _) = m.kind,
               acumulado.count < shownText.count || herramientas.count < (shownTools?.herramientas.count ?? 0) {
                return false
            }
            caughtUpWithShown = true
            return true
        }
        // ⚠️ Un ` ```eb-file ` deja de ser texto y pasa a ser tarjeta. Ver `BloqueEbFile`: es un
        // puente hasta que el relé mande `ghosty/artifact` para todo lo que produce. Sin esto salía
        // el JSON crudo en mitad de la respuesta y el archivo no llegaba a Artefactos.
        func sacarBloquesEb() {
            for hallado in BloqueEbFile.buscar(acumulado, agentID: canal.cuenta.id,
                                               sesionID: sid).reversed() {
                acumulado.removeSubrange(hallado.rango)
                deliveries.record(hallado.entrega)
                let idEntrega = "entrega-\(hallado.entrega.id)"
                if !hilo.mensajes.contains(where: { $0.id == idEntrega }) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        hilo.mensajes.append(Message(id: idEntrega, kind: .entrega(hallado.entrega)))
                    }
                }
            }
        }

        do {
            for try await evento in flujo {
                // ⚠️ Que llegue UN evento es la prueba de que la caja está ahí: se apaga
                // la marca de interrumpido. Sin esto, un hilo que se cortó una vez se
                // quedaba con el cartel de «tu agente sigue con esto» y la cabecera
                // diciendo «Sigue trabajando…» PARA SIEMPRE, aunque la respuesta ya
                // hubiera llegado y estuviera pintada debajo.
                hilo.reenganches = 0
                if hilo.interrumpido {
                    hilo.interrumpido = false
                    refrescarEstado(canal)
                }
                // Al engancharnos no hay turno local: lo hay ALLÁ. En cuanto llega algo se
                // enciende el reloj, o la conversación se vería quieta mientras el agente
                // escribe.
                // ⚠️⚠️ Aquí hubo un dedupe por PREFIJO y borró historial de verdad, en el
                // teléfono de alguien: el backlog llega en trozos, y el primero puede ser
                // de dos letras, así que «quita lo que empiece igual» se llevaba por
                // delante cualquier respuesta anterior que empezara con esas letras.
                //
                // El duplicado que intentaba evitar es real —el hilo que pedimos y el
                // backlog traen lo mismo— pero se arregla al CERRAR, comparando el texto
                // completo. Una copia de más se ve fea; borrar una conversación no se
                // arregla.
                //
                // ⚠️ Pero NO con la repetición de un turno que el servidor ya cerró: al volver
                // del reposo eso encendía el reloj y el botón «Detener» mientras el replay se
                // ponía al día, sobre un turno que había terminado hacía rato. Antes de saber
                // de qué turno es (las herramientas llegan sin id) se le cree al servidor.
                if case .turno(let id) = evento { turnoDelFlujo = id }
                let repeticion = turnoCerrado != nil && (turnoDelFlujo == nil || turnoDelFlujo == turnoCerrado)
                if enganchado, hilo.turno == nil, !repeticion {
                    arrancarCronometro(hilo, titulo: hilo.prompt.isEmpty ? "lo de antes" : hilo.prompt)
                    refrescarEstado(canal)
                }
                switch evento {
                case .turno(let id):
                    // gs ya tiene el turno: desde aquí, soltar este flujo no pierde nada.
                    hilo.isSending = false
                    // La burbuja se llama como el TURNO del servidor. Así el envío, el
                    // enganche tras dormirse y el backlog escriben las tres en la misma,
                    // y no hay nada que deduplicar después.
                    let nueva = "turno-\(id)"
                    if respuesta != nueva {
                        // ⚠️ La burbuja anterior se quita SÓLO si está vacía. Cuando gs no
                        // puede inyectar tu mensaje corta el turno y arranca otro: ese
                        // turno nuevo llega por aquí, y borrar sin mirar se llevaba por
                        // delante lo que el agente YA había escrito antes del corte.
                        if acumulado.isEmpty {
                            hilo.mensajes.removeAll { $0.id == respuesta }
                        } else {
                            acumulado = ""
                            herramientas = []
                            separarTrasHerramienta = false
                        }
                        respuesta = nueva
                        caughtUpWithShown = false
                    }
                    // Las que dejaron oyentes cancelados antes de conocer el turno: sólo
                    // herramientas, sin texto. Son copias del mismo turno.
                    hilo.mensajes.removeAll { m in
                        guard m.id.hasPrefix("resp-"), m.id != nueva,
                              case .agent(let t, _, _) = m.kind else { return false }
                        return t.isEmpty
                    }
                    // El id ya se conoce incluso si el replay todavía no alcanza el
                    // texto parcial que la pantalla enseña; un steer en ese intervalo
                    // también debe quedar antes de esta respuesta.
                    hilo.respuestaEnCursoID = nueva
                    if let a = hilo.anclaArriba, let i = hilo.mensajes.firstIndex(where: { $0.id == a }),
                       hilo.mensajes[i].turnId?.hasPrefix("pending-") == true {
                        hilo.mensajes[i].turnId = id
                    }
                case .agent(let t):
                    if separarTrasHerramienta, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        separarTrasHerramienta = false
                        while acumulado.hasSuffix("\n") { acumulado.removeLast() }
                        if !acumulado.isEmpty { acumulado += "\n\n" }
                    }
                    acumulado += t
                    sacarBloquesEb()
                    if canRepaint() {
                        pintarRespuesta(hilo, id: respuesta, texto: acumulado, herramientas: herramientas,
                                        narrationCuts: narrationCuts)
                    }
                case .reemplazo(let t):
                    // gs corrigió el texto al cerrar (página, tarjeta): manda el suyo entero, y la
                    // narración que quedaba más allá del texto nuevo ya no existe.
                    // ⚠️ El texto de gs trae los mismos ` ```eb-file ` que el vivo: sin sacarlos, el
                    // PDF salía como código crudo en la burbuja (Notch, cuenta del revisor, 18-oct).
                    acumulado = t
                    sacarBloquesEb()
                    narrationCuts = narrationCuts.filter { $0 <= acumulado.count }
                    caughtUpWithShown = true
                    pintarRespuesta(hilo, id: respuesta, texto: acumulado, herramientas: herramientas,
                                    narrationCuts: narrationCuts)
                case .tool(let h):
                    if !acumulado.isEmpty { separarTrasHerramienta = true }
                    // ACP manda la MISMA herramienta varias veces conforme avanza: se
                    // actualiza en su sitio en vez de duplicarla, y así el spinner se
                    // convierte en palomita sin que la lista salte.
                    //
                    // ⚠️ Un update posterior puede venir sin título (sólo con el estado):
                    // se conserva el que ya teníamos o quedaría "herramienta" a secas.
                    if let i = herramientas.firstIndex(where: { $0.id == h.id }) {
                        var v = h
                        if v.titulo == "herramienta" { v.titulo = herramientas[i].titulo }
                        if v.salida == nil { v.salida = herramientas[i].salida }
                        if v.donde == nil { v.donde = herramientas[i].donde }
                        if v.detalle == nil { v.detalle = herramientas[i].detalle }
                        herramientas[i] = v
                    } else {
                        herramientas.append(h)
                        if !acumulado.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            narrationCuts.append(acumulado.count)
                        }
                    }
                    // Lo que está haciendo AHORA, donde el ojo ya está mirando.
                    // ⚠️ Manda la que está CORRIENDO ahora, no «hubo alguna alguna vez».
                    // Con lo segundo, la primera herramienta apagaba la rotación para
                    // siempre y el estado se congelaba en su nombre —o en «Trabajando…»—
                    // durante todo lo que quedara del turno, que suele ser lo más largo.
                    if let viva = herramientas.last(where: \.esperando) {
                        hilo.sinHerramientas = false
                        hilo.turno?.detail = viva.rotulo
                    } else {
                        // Ninguna corriendo: vuelve a mandar el reloj.
                        hilo.sinHerramientas = true
                    }
                    hilo.turno?.step = herramientas.filter { !$0.esperando }.count
                    hilo.turno?.totalSteps = herramientas.count
                    if canRepaint() {
                        pintarRespuesta(hilo, id: respuesta, texto: acumulado, herramientas: herramientas,
                                        narrationCuts: narrationCuts)
                    }
                case .usage(let entrada, let salida):
                    hilo.uso = (entrada, salida)
                case .entrega(var e):
                    // De QUÉ conversación. Sin esto no se puede devolver al hilo al
                    // recargarlo, porque el replay de la caja no trae entregas.
                    e.sessionID = sid
                    // Se guarda ANTES de pintarla: si la app muere entre una cosa y otra,
                    // preferimos una entrega guardada que no se anunció a un anuncio de
                    // algo que ya no está.
                    deliveries.record(e)
                    // Tarjeta propia, no un campo del mensaje: la entrega llega a mitad
                    // del turno y el texto del agente sigue creciendo después. Metida en
                    // la burbuja, cada trozo nuevo la repintaría.
                    // ⚠️ El append va DENTRO de `withAnimation` o la `.transition` de la
                    // tarjeta no corre: SwiftUI anima la inserción sólo si el cambio de
                    // estado ocurre dentro de una transacción animada. Este repo no usa
                    // `.animation(` implícito en ningún sitio, y mezclarlo haría saltar
                    // cosas sin que nada lo explique.
                    // ⚠️ NUNCA dos mensajes con el mismo id en un hilo. Desde que el id
                    // de la entrega es determinista, la misma entrega puede llegar dos
                    // veces al mismo hilo —el relé no dice a qué conversación va, así que
                    // con varios turnos vivos se reparte a todos—. Y un `ForEach` con ids
                    // repetidos no pinta "de más": deja de pintar, y el hilo se queda EN
                    // BLANCO con los mensajes ahí. Es el fallo que se veía como
                    // "escribo y desaparece el historial".
                    let idEntrega = "entrega-\(e.id)"
                    if !hilo.mensajes.contains(where: { $0.id == idEntrega }) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            hilo.mensajes.append(Message(id: idEntrega, kind: .entrega(e)))
                        }
                    }
                case .cerrado:
                    // Un turno ajeno terminó y seguimos vigilando: se cierra como si fuera
                    // nuestro (reloj, palomita, aviso) y se recarga el hilo un respiro
                    // después, porque la copia de gs (mensaje de plataforma, adjunto) se
                    // escribe justo tras el `done`. El siguiente turno estrena burbuja.
                    if acumulado.isEmpty && herramientas.isEmpty {
                        hilo.mensajes.removeAll { $0.kind == .typing }
                    } else {
                        anotar(canal, hilo, chars: acumulado.count, como: .done)
                    }
                    hilo.interrumpido = false
                    cerrarTurno(canal, hilo)
                    // La repetición acabó: lo que llegue ahora ya es un turno nuevo.
                    turnoCerrado = nil
                    acumulado = ""; herramientas = []; narrationCuts = []
                    respuesta = "resp-\(UUID().uuidString.prefix(8))"
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(800))
                        await self?.traerLaConversacion(hilo, de: canal)
                    }
                case .user, .userAttachments, .thought:
                    break
                }
            }
            // ⚠️ Un consumidor CANCELADO sale del bucle limpio —el stream devuelve nil, no
            // lanza— y NO es quien cierra nada. Todo el que cancela `hilo.enVuelo` o pone
            // otro consumidor en su lugar (`send`, `engancharse`) o cierra el turno él mismo
            // (`detener`, `traerLaConversacion` cuando el servidor ya lo cerró).
            // Antes esto sólo cubría al vigilante vacío. Un consumidor con texto reemplazado
            // por `engancharse` llegaba a `cerrarTurno`, que pedía el hilo, veía el turno
            // vivo y volvía a engancharse: un ping-pong que repetía la respuesta desde cero
            // varias veces por segundo (build 47, el «vibrado»).
            if Task.isCancelled { return }
            // ⚠️ Un turno que acaba sin texto NO deja rastro. Aquí se pintaba «El turno
            // cerró sin texto», y salía en sitios donde no era verdad: al engancharse a
            // una conversación en reposo, o cuando la respuesta llegaba por el otro flujo.
            // Una frase inventada en mitad de una conversación es peor que un hueco.
            if acumulado.isEmpty && herramientas.isEmpty {
                hilo.mensajes.removeAll { $0.kind == .typing }
            }
            // Terminó de verdad: nada de esto sigue pendiente.
            hilo.interrumpido = false
            anotar(canal, hilo, chars: acumulado.count, como: .done)
        } catch {
            // ⚠️ Un corte aquí NO es un turno perdido. El trabajo es del servidor y sigue;
            // lo único que se cayó es nuestra oreja. Esto costó una tarde entera de
            // creerlo al revés: la app se rendía sola, decía «vuelve a pedírselo» y
            // ofrecía remandar algo que el agente estaba terminando del otro lado.
            //
            // Así que se marca que sigue trabajando —ahora es verdad— y se vuelve a
            // escuchar. Lo que ya se había escrito se conserva.
            // Cancelado = reemplazado o detenido por quien sí cierra (ver arriba): se va
            // sin tocar el hilo. Repintar aquí `acumulado` podía además ENCOGER la burbuja
            // si este consumidor era un replay a medio camino.
            if Task.isCancelled {
                EasyBitsClient.diag("[turno] \(sid) consumidor reemplazado; lo sigue otro")
                return
            }
            // ⚠️ Un límite del plan NO es un corte: el turno nunca empezó. Tratarlo como corte
            // (volver a escuchar) traía el hilo del servidor —que no guardó tu mensaje— y tu
            // mensaje desaparecía sin ningún aviso. Se quita lo optimista, el texto vuelve al
            // compositor (`envioFallo`) y la conversación enseña por qué.
            if case ACPClient.Fallo.limit(let message) = error {
                hilo.mensajes.removeAll { $0.id == respuesta || $0.kind == .typing }
                if let i = hilo.mensajes.lastIndex(where: { if case .user = $0.kind { return true } else { return false } }) {
                    hilo.mensajes.remove(at: i)
                }
                hilo.envioFallo = true
                hilo.interrumpido = false
                limitNotice = message
                anotar(canal, hilo, chars: 0, como: .failed)
                cerrarTurno(canal, hilo)
                return
            }
            // ⚠️ Cortado ANTES de que gs aceptara el turno: no hay nada allá que escuchar.
            // Reengancharse (lo de abajo) traía el hilo del servidor sin tu mensaje y
            // éste desaparecía callado. Se dice y el compositor lo recupera.
            if !enganchado, hilo.isSending {
                EasyBitsClient.diag("[envío] \(sid) no llegó a salir: \(error)")
                hilo.isSending = false
                hilo.envioFallo = true
                hilo.fallo = "No llegó a salir"
                pintarRespuesta(hilo, id: respuesta,
                                texto: "⚠️ No llegó a tu agente. Vuelve a mandarlo.")
                anotar(canal, hilo, chars: 0, como: .failed)
                cerrarTurno(canal, hilo)
                return
            }
            EasyBitsClient.diag("[turno] \(sid) se cortó: \(error)")
            do {
                // ⚠️ «Sigue trabajando» SÓLO si había trabajo. Un vigilante sobre una
                // conversación en reposo también se corta (bloquear el teléfono, cambiar
                // de red, un deploy de gs) y aquí se marcaba interrumpido igual: el cartel
                // de «tu agente sigue con esto» salía bajo un hilo que no hacía nada, y
                // la lista decía «Sigue trabajando · te aviso» sobre conversaciones
                // paradas. Si no hubo turno ni llegó nada, se vuelve a escuchar y ya.
                let habiaTrabajo = hilo.turno != nil || !acumulado.isEmpty || !herramientas.isEmpty
                hilo.interrumpido = habiaTrabajo
                hilo.fallo = nil
                hilo.reenganches += 1
                if acumulado.isEmpty { hilo.mensajes.removeAll { $0.kind == .typing } }
                else if canRepaint() { pintarRespuesta(hilo, id: respuesta, texto: acumulado, herramientas: herramientas,
                                        narrationCuts: narrationCuts) }
                engancharse(hilo, de: canal, ponerseAlDia: habiaTrabajo)
                // Y sin trabajo no hay turno que cerrar: `cerrarTurno` habría marcado
                // «contestó» (con sonido) por la última burbuja del agente, que era vieja.
                if enganchado && !habiaTrabajo { return }
            }
            anotar(canal, hilo, chars: acumulado.count, como: Task.isCancelled ? .stopped : .failed)
            // Un vigilante en reposo cancelado por `send` no cierra nada: el turno que
            // empieza es del `send`, con su reloj y su typing. Cerrarlo aquí los borraba.
            if enganchado && Task.isCancelled && acumulado.isEmpty && herramientas.isEmpty { return }
        }
        cerrarTurno(canal, hilo)
    }

    /// «Continuar» el run que el servidor cortó: su continuación se pinta como un turno, en una
    /// burbuja nueva, y al acabar se vuelve a vigilar el hilo.
    func continuarCortado() {
        guard let canal = canalActivo, let hilo = canal.hilo, let sid = hilo.sesionID,
              let cut = hilo.cortado, hilo.turno == nil else { return }
        hilo.cortado = nil
        guard !DemoData.encendido else { return }
        arrancarCronometro(hilo, titulo: hilo.prompt.isEmpty ? "lo de antes" : hilo.prompt)
        refrescarEstado(canal)
        hilo.enVuelo?.cancel()
        hilo.enVuelo = Task { [weak self] in
            guard let self, let gs = try? await self.asegurarSocket(canal) as? ClienteGS else { return }
            await self.consumir(gs.continuar(sessionID: sid, runId: cut.runId), canal, hilo, sid: sid,
                                texto: "", respuesta: "resp-\(UUID().uuidString.prefix(8))", enganchado: true)
            if !Task.isCancelled { self.engancharse(hilo, de: canal) }
        }
    }

    func stopTurn() async {
        guard let canal = canalActivo, let hilo = canal.hilo else { return }
        // ⚠️ También sirve para soltar una conversación que creemos trabajando allá pero
        // que no tiene turno local: se le dice al servidor que pare y se limpia aquí. Sin
        // esto, un turno colgado del otro lado dejaba la conversación inutilizable.
        if hilo.turno == nil, hilo.interrumpido, let sid = hilo.sesionID {
            hilo.interrumpido = false
            hilo.enVuelo?.cancel(); hilo.enVuelo = nil
            refrescarEstado(canal)
            Task { [acp = canal.acp] in await acp?.cancelar(sid) }
            return
        }
        detener(canal, hilo)
    }

    /// Detiene UN turno. La flota la usa para parar sin ir a la conversación.
    ///
    /// ⚠️ Cancelar aquí no bastaba: sin `session/cancel` el agente seguía trabajando —y
    /// cobrando— hasta terminar. Ahora se le dice a la caja. Ver `ACPClient.cancelar`.
    func detener(_ canal: AgentChannel, _ hilo: ChatThread) {
        hilo.enVuelo?.cancel()
        if let sid = hilo.sesionID { Task { [acp = canal.acp] in await acp?.cancelar(sid) } }
        cerrarTurno(canal, hilo, avisar: false)
        hilo.mensajes.removeAll { $0.kind == .typing }
    }

    /// Para TODO lo que un agente tenga en marcha.
    func detenerTodo(_ canal: AgentChannel) {
        for h in canal.enCurso { detener(canal, h) }
    }

    func decide(_ request: PermissionRequest, _ decision: PermissionDecision) async {
        // El permiso puede ser de CUALQUIER canal: uno pide permiso mientras miras a
        // otro, y contestarle desde la flota tiene que llegar a su turno detenido.
        guard let (canal, hilo) = channels.values.compactMap({ c -> (AgentChannel, ChatThread)? in
            guard let h = c.threads.first(where: { $0.pendingPermission?.id == request.id })
            else { return nil }
            return (c, h)
        }).first else { return }

        // Si viene de la caja, hay que contestarle: el turno está detenido esperando.
        if let p = hilo.permisoACP, "\(p.id)" == request.id, let cliente = canal.acp {
            let opcion = Self.elegirOpcion(decision, entre: p.opciones)
            do {
                try await cliente.responderPermiso(p.id, opcion: opcion)
            } catch {
                // ⚠️ Era un `try?` seguido de borrar la petición, y ése es el peor fallo
                // mudo posible aquí: la pantalla daba el permiso por contestado y el turno
                // del agente se quedaba detenido AL OTRO LADO, para siempre y sin forma de
                // reintentar. Si no llegó, la pregunta se queda en pantalla.
                canal.estadoHilos = .fallo("No pude contestarle a tu agente. Inténtalo otra vez.")
                return
            }
            hilo.permisoACP = nil
        }
        hilo.pendingPermission = nil
        refrescarEstado(canal)
        permissionHistory.insert(
            PermissionRecord(id: request.id,
                             icon: request.kind == .email ? .document : .cart,
                             title: request.question, detail: request.detail,
                             outcome: etiqueta(decision)), at: 0)
    }

    func respondToPR(_ card: PullRequestCard, approve: Bool) async {
        await send(approve ? "Aprueba el \(card.reference)."
                           : "Pide cambios en el \(card.reference) y deja el comentario en la línea del bloqueante.")
    }

    /// Cierra la bitácora del turno. El tiempo sale del cronómetro que ya corría;
    /// los tokens, del evento `usage` que manda la caja.
    private func anotar(_ canal: AgentChannel, _ hilo: ChatThread, chars: Int, como: TurnRecord.Outcome) {
        let inicio = hilo.inicio ?? Date()
        bitacora.registrar(TurnRecord(
            id: UUID().uuidString,
            agentID: canal.cuenta.id,
            agentName: canal.cuenta.name,
            prompt: hilo.prompt,
            startedAt: inicio,
            seconds: max(0, Int(Date().timeIntervalSince(inicio))),
            inputTokens: hilo.uso.entrada,
            outputTokens: hilo.uso.salida,
            outcome: como,
            replyChars: chars))
    }

    /// Mete lo que acabas de escribir en el turno que ya corre.
    ///
    /// ⚠️ Lo que NO hace es tan importante como lo que hace: no cancela `hilo.enVuelo`, no
    /// lo espera, no abre SSE y no crea burbuja de respuesta. Todo eso ya existe y sigue
    /// vivo; duplicarlo escribiría el mismo texto dos veces en la misma burbuja.
    private func steerear(_ texto: String, hilo: ChatThread, canal: AgentChannel, sid: String) async {
        let turnId = UUID().uuidString.lowercased()
        let mensaje = Message(id: UUID().uuidString, kind: .user(texto, adjuntos: [], steer: true), turnId: turnId)
        let respuestaOriginal = hilo.respuestaEnCursoID
        // Si ya hay respuesta parcial, la corrección queda justo antes de ella para que
        // el texto que siga llegando se lea como la respuesta al steer.
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            hilo.ponerSteer(mensaje)
        }
        hilo.anclaArriba = mensaje.id
        hilo.sendCount += 1
        hilo.tocado = Date()
        guardarYa(canal)
        // En la demo no hay servidor: entró y ya. Es lo que deja fotografiar la marca.
        guard !DemoData.encendido else { return }
        do {
            let cliente = try await asegurarSocket(canal)
            let entro = try await cliente.mandarMas(sessionID: sid, texto: texto, turnId: turnId)
            guard !entro else { return }
            // AG-UI: gs no pudo inyectarlo (409 `run_active`) y el turno vivo SIGUE intacto; el
            // mensaje no llegó. Se guarda y sale como turno normal en cuanto ése termine
            // (`agui-adopcion.md` §0.7b). Mientras, queda en su lugar sin la marca de steer.
            marcarSinSteer(mensaje.id, en: hilo, despuesDe: respuestaOriginal)
            Task { [weak self] in
                // Hasta 20 min: lo que tarda en cortarse por silencio un turno colgado.
                for _ in 0..<2400 where hilo.turno != nil { try? await Task.sleep(for: .milliseconds(500)) }
                guard let self, hilo.turno == nil else { return }
                hilo.mensajes.removeAll { $0.id == mensaje.id }
                await self.send(texto, adjuntos: [], a: canal.cuenta.id)
            }
        } catch {
            marcarSinSteer(mensaje.id, en: hilo, despuesDe: respuestaOriginal)
            hilo.envioFallo = true
            hilo.fallo = "No llegó a salir"
        }
    }

    /// Quita la marca de «añadido a lo que hace» cuando resultó que no entró.
    private func marcarSinSteer(_ id: String, en hilo: ChatThread, despuesDe respuestaID: String?) {
        guard let i = hilo.mensajes.firstIndex(where: { $0.id == id }),
              case .user(let t, let adj, _) = hilo.mensajes[i].kind else { return }
        let mensaje = Message(id: id, kind: .user(t, adjuntos: adj, steer: false))
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            // Si el servidor no lo inyectó, vuelve a su lugar cronológico: después de la
            // respuesta parcial que no llegó a modificar.
            if let respuestaID,
               respuestaID != id,
               let respuesta = hilo.mensajes.firstIndex(where: { $0.id == respuestaID }),
               i < respuesta {
                hilo.mensajes.remove(at: i)
                if let respuestaActual = hilo.mensajes.firstIndex(where: { $0.id == respuestaID }) {
                    hilo.mensajes.insert(mensaje, at: respuestaActual + 1)
                } else {
                    hilo.mensajes.append(mensaje)
                }
            } else {
                hilo.mensajes[i] = mensaje
            }
        }
    }

    /// Traduce nuestra decisión al `optionId` que ofreció el agente. Los nombres
    /// los pone él, así que se buscan por forma en vez de asumir un catálogo fijo.
    private static func elegirOpcion(_ d: PermissionDecision,
                                     entre opciones: [(id: String, nombre: String, tipo: String)]) -> String {
        func buscar(_ agujas: [String]) -> String? {
            for a in agujas {
                if let o = opciones.first(where: { $0.tipo.lowercased().contains(a) || $0.id.lowercased().contains(a) }) {
                    return o.id
                }
            }
            return nil
        }
        switch d {
        case .allowOnce:    return buscar(["allow_once", "once", "allow"]) ?? opciones.first?.id ?? "allow"
        case .allowForTask: return buscar(["allow_always", "always", "session", "allow"]) ?? opciones.first?.id ?? "allow"
        case .deny:         return buscar(["reject", "deny", "cancel"]) ?? opciones.last?.id ?? "reject"
        }
    }
    // MARK: - Fallos

    /// Lo que se le enseña a una persona cuando un turno no llega a su fin.
    ///
    /// ⚠️ Aquí había noventa líneas clasificando errores por dominio y número —POSIX 53,
    /// 54, 57, `URLError` por código, timeouts por método— para adivinar si el trabajo
    /// seguía vivo al otro lado. Esa pregunta ya no existe: el turno es del servidor y
    /// sigue. Lo único que puede pasar aquí es que se cayera NUESTRA conexión, y eso se
    /// arregla volviendo a escuchar, no interpretando el número del error.
    static func mensajeDeFallo(_ error: Error, parcial: String) -> String {
        let detalle: String
        if let f = error as? ACPClient.Fallo, case .remoto(let m) = f {
            detalle = m
        } else {
            detalle = "No pude terminar de traer la respuesta. Vuelve a abrir la conversación."
        }
        return parcial.isEmpty ? "⚠️ \(detalle)" : parcial + "\n\n⚠️ \(detalle)"
    }

    // MARK: - Interno

    /// Los mensajes recargados que SON los que ya había conservan su id local.
    ///
    /// ⚠️ Recargar el hilo (al cerrar el turno, al volver del fondo) cambiaba los ids: tu
    /// mensaje anclado arriba dejaba de existir, su aire se iba y el hilo daba un brinco
    /// justo al terminar; y una fila con id nuevo es una vista nueva, que se vuelve a
    /// animar. Es el mismo arreglo que en la Mac (`ChatStore.conservarIDs`).
    ///
    /// Se empareja por rol y en orden (el 3.er mensaje tuyo con el 3.º tuyo, la 2.ª
    /// respuesta con la 2.ª), y sólo si el contenido coincide: el texto igual o uno el
    /// principio del otro (el stream y el replay pueden diferir en el final). Lo que no
    /// coincide se queda con el id nuevo; nada se inventa.
    static func conservarIDs(_ nuevos: [Message], de viejos: [Message]) -> [Message] {
        guard !viejos.isEmpty else { return nuevos }
        func rol(_ m: Message) -> Int? {
            switch m.kind {
            case .user: return 0
            case .agent: return 1
            case .sistema: return 2
            default: return nil
            }
        }
        func texto(_ m: Message) -> String {
            switch m.kind {
            case .user(let t, _, _): return t.trimmingCharacters(in: .whitespacesAndNewlines)
            case .agent(let t, _, _): return t.trimmingCharacters(in: .whitespacesAndNewlines)
            case .sistema(let t): return t
            default: return ""
            }
        }
        func coincide(_ a: String, _ b: String) -> Bool {
            if a == b { return true }
            guard !a.isEmpty, !b.isEmpty else { return false }
            return a.hasPrefix(b) || b.hasPrefix(a)
                || (a.count >= 40 && b.count >= 40 && a.prefix(40) == b.prefix(40))
        }
        var porRol: [Int: [Message]] = [:]
        for v in viejos { if let r = rol(v) { porRol[r, default: []].append(v) } }
        // ⚠️ La cola del servidor (`tail`) puede empezar más tarde que lo que había: se
        // alinea por el FINAL, que es donde coinciden.
        var cuentaNuevos: [Int: Int] = [:]
        for n in nuevos { if let r = rol(n) { cuentaNuevos[r, default: 0] += 1 } }
        var cuenta: [Int: Int] = [:]
        var usados = Set<String>()
        let idsNuevos = Set(nuevos.map(\.id))
        return nuevos.map { n in
            guard let r = rol(n) else { return n }
            let k = cuenta[r, default: 0]
            cuenta[r] = k + 1
            guard let lista = porRol[r] else { return n }
            // Primero alineado por el final; si ahí no coincide, por el principio.
            for j in [k + lista.count - cuentaNuevos[r, default: 0], k] where j >= 0 && j < lista.count {
                let v = lista[j]
                guard v.id != n.id, !usados.contains(v.id), !idsNuevos.contains(v.id),
                      coincide(texto(v), texto(n)) else { continue }
                usados.insert(v.id)
                return Message(id: v.id, kind: n.kind)
            }
            return n
        }
    }

    private func pintarRespuesta(_ hilo: ChatThread, id: String, texto: String,
                                 herramientas: [Herramienta] = [], narrationCuts: [Int] = []) {
        hilo.mensajes.removeAll { $0.kind == .typing }
        if hilo.turno != nil { hilo.respuestaEnCursoID = id }
        // Nunca debería pasar desde `puedePintar` en `consumir`: es la prueba de que no volvió.
        if let m = hilo.mensajes.first(where: { $0.id == id }), case .agent(let previous, _, _) = m.kind,
           texto.count < previous.count {
            EasyBitsClient.diag("[hilo] encoge \(id): \(previous.count)→\(texto.count)")
        }
        let tools: ToolRun? = herramientas.isEmpty ? nil
            : ToolRun(herramientas: herramientas, narrationCuts: narrationCuts)
        hilo.poner(Message(id: id, kind: .agent(text: texto, tools: tools, trailing: nil),
                           turnId: id.hasPrefix("turno-") ? String(id.dropFirst(6)) : nil))
    }

    /// `avisar` es lo que distingue un turno que ACABÓ de uno que paraste tú o que
    /// tiraste al abrir conversación nueva. Sin esta distinción, detener a un agente
    /// desde la flota te mandaba una notificación diciendo que había terminado.
    private func cerrarTurno(_ canal: AgentChannel, _ hilo: ChatThread, avisar: Bool = true) {
        // ⚠️ Un turno que se cortó NO terminó, y esta función corre igual por ese camino:
        // marcaba «contestó», sonaba la burbuja y mandaba un aviso diciendo que el agente
        // había acabado, justo cuando lo que había pasado era que bloqueaste el teléfono.
        // El reloj sí se limpia —el turno local ya no existe—, pero la conversación queda
        // pendiente hasta que se recoja de verdad.
        // ⚠️ «Hubo turno» también cuando lo escuchamos sin haberlo mandado: al
        // engancharse a una conversación que estaba trabajando, el turno local puede no
        // existir, y sin esto la conversación terminaba sin ponerse la palomita — parecía
        // que seguía pendiente cuando ya había contestado.
        let hubo = (hilo.turno != nil || hilo.mensajes.last?.esDelAgente == true)
            && !hilo.interrumpido
        hilo.cronometro?.cancel(); hilo.cronometro = nil
        hilo.turno = nil; hilo.inicio = nil
        hilo.respuestaEnCursoID = nil
        if hubo {
            hilo.termino = Date()
            // Visto sólo si lo estabas mirando de verdad. Si no, la conversación queda
            // marcada como "contestó" hasta que entres, y suena.
            hilo.visto = hilo.clave == hiloActivo?.clave && !Avisos.enElFondo
            if !hilo.visto { Avisos.sonarFin() }
        }
        refrescarEstado(canal)
        // Si se llegó a esta conversación con el turno YA corriendo —un push de algo que
        // el agente hacía desde la Mac—, el servidor no dio el historial y sólo se pintó
        // lo que trajo el SSE. Ahora que el turno cerró sí se puede pedir lo de antes,
        // que si no falta para siempre.
        if let sid = hilo.sesionID {
            Task { [weak self, weak canal] in
                guard let self, let canal,
                      let cliente = try? await self.asegurarSocket(canal),
                      await cliente.faltaHistorial(de: sid) else { return }
                EasyBitsClient.diag("[hilo] \(sid): el turno cerró, ahora sí pido lo de antes")
                await self.traerLaConversacion(hilo, de: canal)
            }
        }
        // El turno acabó: es el momento en que la conversación está completa y vale la
        // pena escribirla. Guardar en cada trozo del streaming sería escribir el archivo
        // decenas de veces por respuesta.
        guardarHilos(canal)
        // Sólo si NO lo estabas mirando. Avisar de algo que acabas de ver aparecer en
        // pantalla es ruido.
        // ⚠️ Por HILO, no por agente: con tres conversaciones del agente que miras, dos
        // podían terminar sin avisarte de ninguna sólo porque el agente era el activo.
        // ⚠️ El aviso LOCAL es sólo para lo que pasa con la app DELANTE: «terminó el otro
        // hilo mientras mirabas éste». Con la app en el fondo avisa el servidor, que es el
        // único que puede hacerlo con el teléfono bloqueado — y que además es el único que
        // sabe de verdad cuándo terminó el turno, porque es suyo.
        //
        // Sin esta condición salían los dos: el local al volver y el push por detrás.
        // ⚠️ Y con push registrado, NUNCA: el del servidor también llega con la app
        // delante. Se veía como «manda doble push, cuando responde y cuando termina».
        if avisar, hubo, hilo.clave != hiloActivo?.clave, !Avisos.enElFondo, !Avisos.hayPush {
            Avisos.avisar(titulo: "\(canal.cuenta.name) terminó",
                          cuerpo: hilo.prompt.isEmpty ? "Tu agente acabó el turno." : hilo.prompt,
                          agentID: canal.cuenta.id, sesion: hilo.sesionID)
        }
        if hubo, hilo.clave != hiloActivo?.clave { sinVer.insert(canal.cuenta.id) }
        // ⚠️ La caja NO guarda un hilo hasta que tiene mensajes: `session/new` no
        // aparece en `session/list` hasta el primer turno. Por eso la lista se
        // refresca al cerrar, o un hilo recién creado no se vería nunca.
        Task { [weak canal] in
            guard let canal, let cliente = canal.acp else { return }
            if let frescos = try? await cliente.sesiones() { canal.remoteSessions = frescos }
        }
    }

    /// El cronómetro corre en el cliente porque la caja no manda progreso por paso:
    /// el contrato sólo trae `chunk` · `usage` · `done`. Mejor un reloj honesto que
    /// una barra inventada.
    /// Un turno de mentira para el modo demo: tres herramientas y una respuesta que
    /// llega por trozos. Sólo para mirar la UI; no toca nada real.
    private func turnoDeDemo(_ canal: AgentChannel, _ hilo: ChatThread, respuesta: String) async {
        // `GHOSTY_DEMO_IMAGEN=1`: el turno crea una imagen (pasos en vivo + la caja
        // «Creando imagen» que se revela), para mirarla sin la caja de verdad.
        if Gancho.valor("GHOSTY_DEMO_IMAGEN") == "1" {
            await turnoDeDemoConImagen(canal, hilo, respuesta: respuesta)
            return
        }
        var herramientas: [Herramienta] = []
        let pasos: [(String, Herramienta.Clase, String)] = [
            ("Buscar en la web", .search, "Clay.com plataforma ventas qué es 2026"),
            ("Leer página", .fetch, "https://clay.com/pricing"),
            ("Resumir", .think, "Resumiendo qué es Clay, sus funciones, precios y críticas"),
        ]
        for (i, paso) in pasos.enumerated() {
            try? await Task.sleep(for: .seconds(1.6))
            if Task.isCancelled { return }
            herramientas.append(Herramienta(id: "demo-\(i)", titulo: paso.0, clase: paso.1,
                                            estado: .corriendo, salida: nil, donde: nil, detalle: paso.2))
            hilo.sinHerramientas = false
            hilo.turno?.detail = paso.2
            pintarRespuesta(hilo, id: respuesta, texto: "", herramientas: herramientas)
            try? await Task.sleep(for: .seconds(1.4))
            herramientas[i].estado = .hecha
            herramientas[i].salida = "ok"
            pintarRespuesta(hilo, id: respuesta, texto: "", herramientas: herramientas)
        }
        let texto = "**Clay** es una plataforma de prospección: junta datos de decenas de fuentes, enriquece listas y automatiza el alcance. Cobra por créditos, y lo que más critican es que el precio escala rápido."
        var acumulado = ""
        for palabra in texto.split(separator: " ") {
            try? await Task.sleep(for: .milliseconds(70))
            if Task.isCancelled { return }
            acumulado += (acumulado.isEmpty ? "" : " ") + palabra
            pintarRespuesta(hilo, id: respuesta, texto: acumulado, herramientas: herramientas)
        }
        cerrarTurno(canal, hilo)
    }

    /// Dos pasos, la herramienta de imagen (segundos que dura la caja «Creando imagen»),
    /// la entrega de un PNG dibujado aquí y el texto. Los segundos salen de
    /// `GHOSTY_DEMO_IMAGEN_SEG` (8 por defecto).
    private func turnoDeDemoConImagen(_ canal: AgentChannel, _ hilo: ChatThread, respuesta: String) async {
        var herramientas: [Herramienta] = []
        let pasos: [(String, Herramienta.Clase, String)] = [
            ("Leer archivo", .read, "marca/paleta.md"),
            ("Buscar en la web", .search, "ilustración plana fantasma morado"),
        ]
        for (i, paso) in pasos.enumerated() {
            try? await Task.sleep(for: .seconds(1.4))
            if Task.isCancelled { return }
            herramientas.append(Herramienta(id: "demo-img-\(i)", titulo: paso.0, clase: paso.1,
                                            estado: .corriendo, salida: nil, donde: nil, detalle: paso.2))
            hilo.sinHerramientas = false
            hilo.turno?.detail = paso.2
            pintarRespuesta(hilo, id: respuesta, texto: "", herramientas: herramientas)
            try? await Task.sleep(for: .seconds(1.6))
            herramientas[i].estado = .hecha
            herramientas[i].salida = "ok"
            pintarRespuesta(hilo, id: respuesta, texto: "", herramientas: herramientas)
        }
        try? await Task.sleep(for: .seconds(0.8))
        herramientas.append(Herramienta(id: "demo-img-crear", titulo: "Creando imagen", clase: .imagen,
                                        estado: .corriendo, salida: nil, donde: nil,
                                        detalle: "Un fantasma morado saludando"))
        hilo.turno?.detail = "Creando imagen"
        pintarRespuesta(hilo, id: respuesta, texto: "", herramientas: herramientas)
        let seg = Double(Gancho.valor("GHOSTY_DEMO_IMAGEN_SEG") ?? "") ?? 8
        try? await Task.sleep(for: .seconds(seg))
        if Task.isCancelled { return }
        herramientas[herramientas.count - 1].estado = .hecha
        pintarRespuesta(hilo, id: respuesta, texto: "", herramientas: herramientas)
        try? await Task.sleep(for: .seconds(0.6))
        var e = Delivery(id: "demo-imagen-\(respuesta)", agentID: canal.cuenta.id, sessionID: hilo.sesionID,
                        forma: .archivo, title: "fantasma.png", receivedAt: Date())
        e.mime = "image/png"
        e.datos = Self.imagenDeDemo()
        let idEntrega = "entrega-\(e.id)"
        if !hilo.mensajes.contains(where: { $0.id == idEntrega }) {
            hilo.mensajes.append(Message(id: idEntrega, kind: .entrega(e)))
        }
        try? await Task.sleep(for: .seconds(1.8))
        let texto = "Listo: un fantasma morado saludando, en plano y con sombra dura. Si quieres otro fondo o más contraste, toca **Editar**."
        var acumulado = ""
        for palabra in texto.split(separator: " ") {
            try? await Task.sleep(for: .milliseconds(70))
            if Task.isCancelled { return }
            acumulado += (acumulado.isEmpty ? "" : " ") + palabra
            pintarRespuesta(hilo, id: respuesta, texto: acumulado, herramientas: herramientas)
        }
        cerrarTurno(canal, hilo)
    }

    /// Un PNG 4:3 dibujado a mano: fondo menta, un fantasma morado con sombra dura.
    private static func imagenDeDemo() -> Data? {
        let tam = CGSize(width: 1200, height: 900)
        let img = UIGraphicsImageRenderer(size: tam, format: {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f
        }()).image { ctx in
            let g = ctx.cgContext
            UIColor(red: 0.52, green: 0.87, blue: 0.80, alpha: 1).setFill()
            g.fill(CGRect(origin: .zero, size: tam))
            UIColor(red: 0.98, green: 0.75, blue: 0.14, alpha: 1).setFill()
            g.fillEllipse(in: CGRect(x: 880, y: 90, width: 200, height: 200))
            func fantasma(_ dx: CGFloat, _ dy: CGFloat) -> UIBezierPath {
                let p = UIBezierPath()
                p.move(to: CGPoint(x: 400 + dx, y: 720 + dy))
                p.addLine(to: CGPoint(x: 400 + dx, y: 420 + dy))
                p.addArc(withCenter: CGPoint(x: 600 + dx, y: 420 + dy), radius: 200,
                         startAngle: .pi, endAngle: 0, clockwise: true)
                p.addLine(to: CGPoint(x: 800 + dx, y: 720 + dy))
                for i in 0..<4 {
                    let x = 800 - CGFloat(i) * 100 + dx
                    p.addQuadCurve(to: CGPoint(x: x - 100, y: 720 + dy),
                                   controlPoint: CGPoint(x: x - 50, y: 660 + dy))
                }
                p.close()
                return p
            }
            UIColor(red: 0.08, green: 0.08, blue: 0.11, alpha: 1).setFill()
            fantasma(24, 24).fill()
            UIColor(red: 0.36, green: 0.29, blue: 0.84, alpha: 1).setFill()
            let f = fantasma(0, 0)
            f.fill()
            UIColor(red: 0.08, green: 0.08, blue: 0.11, alpha: 1).setStroke()
            f.lineWidth = 12
            f.stroke()
            UIColor.white.setFill()
            g.fillEllipse(in: CGRect(x: 510, y: 380, width: 60, height: 80))
            g.fillEllipse(in: CGRect(x: 630, y: 380, width: 60, height: 80))
        }
        return img.pngData()
    }

    private func arrancarCronometro(_ hilo: ChatThread, titulo: String) {
        hilo.inicio = Date()
        hilo.turno = TurnActivity(id: UUID().uuidString, title: titulo,
                                  detail: "Pensando…", step: 0, totalSteps: 0, elapsed: "0:00")
        hilo.cronometro?.cancel()
        hilo.cronometro = Task { [weak hilo] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let hilo, let inicio = hilo.inicio else { return }
                let s = Int(Date().timeIntervalSince(inicio))
                hilo.turno?.elapsed = String(format: "%d:%02d", s / 60, s % 60)
                // ⚠️ Sin esto el estado se queda congelado en «Pensando…» cuando la caja
                // no manda herramientas, y un turno de tres minutos diciendo siempre lo
                // mismo se lee como colgado. NO inventa progreso —no hay pasos que
                // contar—: dice la única verdad que tenemos, cuánto lleva, y a partir de
                // un rato que se puede detener.
                if hilo.sinHerramientas { hilo.turno?.detail = Self.comoVa(s) }
            }
        }
    }

    /// Qué decir de un turno del que sólo sabemos cuánto lleva.
    static func comoVa(_ segundos: Int) -> String {
        switch segundos {
        // En PRIMERA persona: lo dice la mascota, al lado suyo, en el hilo. «Sigue en
        // ello» leído junto a Ghosty sonaba a que hablaba de otro.
        // Las mismas que Android (`TurnPhrases.kt`) y la web (bliss, 8-oct).
        case ..<6:   return "Pensando…"
        case ..<15:  return "Trabajando…"
        case ..<30:  return "Ghostyando…"
        case ..<60:  return "Estoy en ello…"
        case ..<120: return "Esto me lleva un poco…"
        case ..<300: return "Llevo un buen rato…"
        default:     return "Me está tomando mucho — puedes detenerme"
        }
    }

    private func primeraFrase(_ t: String) -> String {
        let c = t.prefix(60)
        return c.count < t.count ? c + "…" : String(c)
    }

    private func etiqueta(_ d: PermissionDecision) -> String {
        switch d {
        case .allowOnce: return "Permitido esta vez · ahora"
        case .allowForTask: return "Permitido para esa tarea · ahora"
        case .deny: return "Rechazado · ahora"
        }
    }

    /// Un canal por agente, con lo guardado pintado ya.
    ///
    /// ⚠️ Los canales se crean AQUÍ y no bajo demanda desde una vista: crearlos al leerlos
    /// sería mutar estado observado durante el pintado, y eso repinta en bucle. Un canal
    /// que ya existe conserva su turno vivo entre recargas.
    private func montarCanales() {
        guard !cuentas.isEmpty else { return }
        let activo = Credentials.activeID
        // Sin uno guardado, el que usaste más recientemente (lo dice gs); si ninguno
        // tiene uso, el primero. Antes era el primero a secas, y con cuatro «Ghosty»
        // abría el vacío.
        let masReciente = cuentas.max { ($0.ultimaActividad ?? .distantPast) < ($1.ultimaActividad ?? .distantPast) }
        selectedAgentID = cuentas.contains(where: { $0.id == activo }) ? activo! : (masReciente?.id ?? cuentas[0].id)
        // leerlos sería mutar estado observado durante el pintado, y eso repinta en
        // bucle. Un canal que ya existe conserva su turno vivo entre recargas.
        var newChannels: [AgentChannel] = []
        for c in cuentas where channels[c.id] == nil {
            let canal = AgentChannel(cuenta: c)
            // Lo guardado se pinta ANTES de hablar con la caja. Es todo el punto: el
            // historial y el hilo salen al instante y se afinan cuando la caja conteste.
            let threads = cache.lista(c.id)
            if !threads.isEmpty {
                canal.remoteSessions = threads
                canal.estadoHilos = .listo
            }
            // Se lee ANTES de abrir nada: cada `abrir` cambia `activa` y la volvería a anotar.
            let recordada = UserDefaults.standard.string(forKey: AgentChannel.llaveActiva(c.id))
            for guardado in cache.abiertos(c.id) {
                let h = canal.abrir(guardado.sesionID)
                h.mensajes = guardado.mensajes
                h.sospechoso = guardado.sospechoso
            }
            // Siempre hay una conversación donde escribir: si no había ninguna guardada,
            // se abre una vacía. Sin esto el compositor no tendría a qué mandar.
            if canal.threads.isEmpty { canal.abrir() }
            // La que se estaba mirando; si no hay, la más reciente según la lista de gs
            // guardada. ⚠️ `threads.last` a secas era al azar: `abiertos` sale de un diccionario.
            let reciente = threads.filter { canal.hilo(sesion: $0.id) != nil }
                .max { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }
                .flatMap { canal.hilo(sesion: $0.id) }
            canal.activa = (recordada.flatMap { canal.hilo(sesion: $0) } ?? reciente ?? canal.threads.last)?.clave
            channels[c.id] = canal
            newChannels.append(canal)
            // ⚠️ Al ARRANCAR también hay que volver a escuchar. Si el turno siguió
            // mientras la app estaba cerrada —que es justo lo que se compró con este
            // transporte—, la conversación se abriría enseñando tu mensaje y ninguna
            // respuesta, y el agente escribiendo sin público.
            // ⚠️ Quién tiene la verdad de qué conversaciones hay es el SERVIDOR, no el
            // caché del teléfono. Si la app muere de golpe, lo último que escribiste no
            // llegó ni a guardarse, y al abrir aparecía una conversación en blanco
            // mientras el agente contestaba del otro lado.
        }
        // ⚠️ En ronda (`catchUpFleet`): todos a la vez, el de tu conversación llegaba 20 s
        // tarde, después de que ya le habías escrito (bliss, 8-oct).
        if !newChannels.isEmpty { catchUpFleet(newChannels) }
        startAccountEvents()
        for id in channels.keys where !cuentas.contains(where: { $0.id == id }) {
            channels[id]?.soltar(); channels[id] = nil
        }
        // El aviso que se tocó con la app cerrada, ahora que ya hay dónde llevarlo.
        applyPendingNotice()
        aplicarCompartido()
    }
}

// MARK: - Sync v2: el hilo por `seq`, fundido y nunca reemplazado

extension LiveAgentStore {
    /// `syncV2` de la config remota (apagada si no viene). En Debug, `GHOSTY_SYNC_V2=1`.
    var syncV2: Bool {
        #if DEBUG
        if Gancho.valor("GHOSTY_SYNC_V2") == "1" { return true }
        #endif
        return AppConfig.shared.values.flags["syncV2"] == true
    }

    /// Trae lo NUEVO de una conversación (`after=` el último `seq` que hay) y lo funde.
    /// Sin nada con `seq` (primera vez, o caché de antes de v2) baja la última página.
    func pullThread(_ hilo: ChatThread, de canal: AgentChannel) async {
        guard let sid = hilo.sesionID else { return }
        let key = "\(canal.cuenta.id)|\(sid)"
        if trayendo.contains(key) {
            while trayendo.contains(key), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            return
        }
        trayendo.insert(key)
        let ok = await pullThreadPage(hilo, sid: sid, de: canal)
        trayendo.remove(key)
        // Un gs sin la ruta nueva: lo de siempre.
        if !ok { await traerLaConversacion(hilo, de: canal, legacy: true) }
    }

    /// `false` = la ruta nueva no existe en este gs.
    private func pullThreadPage(_ hilo: ChatThread, sid: String, de canal: AgentChannel) async -> Bool {
        let agent = canal.cuenta.id
        hilo.loadError = nil
        let sendsAtStart = hilo.sendCount
        let meta = cache.meta(agent, session: sid)
        // ⚠️ Una vez por hilo, la página entera aunque ya esté guardado: lo guardado antes del
        // 18-oct perdió las tarjetas de entrega al fundirse (`ThreadMerge` regla 6) y un delta
        // vacío no trae archivos, así que nunca volvían.
        // `StepNames1` (22-nov): lo guardado con el nombre crudo del paso («Box create») vuelve
        // a pasar una vez por gs para tomar el título de ahora (`ThreadMerge.relabel`).
        let repairKey = "threadDeliveriesRepair1.StepNames1.\(agent).\(sid)"
        let needsRepair = !UserDefaults.standard.bool(forKey: repairKey)
        let knownSeq = meta?.epoch == nil || needsRepair ? nil : hilo.mensajes.compactMap(\.seq).max()
        // Un hilo recortado en la caché (sus últimos 20) tiene más arriba: sin esto se quedaba
        // sin centinela y no había cómo subir.
        if meta?.hasMoreBefore == true { hilo.hasMoreBefore = true }
        let started = Date()
        do {
            guard let gs = try await asegurarSocket(canal) as? ClienteGS else { return false }
            var page = try await gs.messages(sid, agentID: agent, after: knownSeq)
            var base = hilo.mensajes
            var delta = knownSeq != nil
            if delta, page.epoch != meta?.epoch {
                // gs volvió a copiar el hilo y renumeró: lo guardado ya no casa.
                EasyBitsClient.diag("[sync] \(sid): cambió la copia (\(meta?.epoch ?? "-")→\(page.epoch ?? "-")); bajo la última página")
                page = try await gs.messages(sid, agentID: agent)
                delta = false
            }
            // Un hueco grande: mejor la última página que cien viajes.
            var rounds = 0
            while delta, page.hasMoreAfter, rounds < 3, let last = page.lastSeq ?? page.messages.compactMap(\.seq).max() {
                let more = try await gs.messages(sid, agentID: agent, after: last)
                page.messages += more.messages
                page.hasMoreAfter = more.hasMoreAfter
                page.files.merge(more.files) { a, _ in a }
                rounds += 1
            }
            if delta, page.hasMoreAfter {
                page = try await gs.messages(sid, agentID: agent)
                delta = false
            }
            if !delta {
                // Lo que había sin `seq` (caché de antes de v2) lo sustituye la página; se
                // quedan lo que aún sube y lo del turno vivo.
                let live = hilo.respuestaEnCursoID.flatMap { $0.hasPrefix("turno-") ? String($0.dropFirst(6)) : nil }
                base = base.filter { m in
                    guard m.seq == nil, let t = m.turnId else { return false }
                    return t.hasPrefix("pending-") || (hilo.turno != nil && t == live)
                        || (hilo.isSending && m.id == hilo.anclaArriba)
                }
            }
            // ⚠️ Pedida antes de tu último envío: es una foto vieja (ver `ChatThread.sendCount`).
            guard hilo.sendCount == sendsAtStart else {
                EasyBitsClient.diag("[sync] \(sid): la página se pidió antes de tu envío; se descarta")
                return true
            }
            let liveTurn = hilo.turno == nil ? nil
                : hilo.respuestaEnCursoID.flatMap { $0.hasPrefix("turno-") ? String($0.dropFirst(6)) : nil }
            // El servidor dice que TU turno ya cerró y aquí sigue abierto: la app se durmió.
            if hilo.turno != nil, !hilo.isSending, let u = page.lastTurn, u.turnId == liveTurn,
               !["running", "queued"].contains(u.estado) {
                EasyBitsClient.diag("[sync] \(sid): el servidor ya cerró el turno (\(u.estado)); suelto el local")
                hilo.enVuelo?.cancel(); hilo.enVuelo = nil
                hilo.interrumpido = false
                cerrarTurno(canal, hilo)
            }
            var merged = ThreadMerge.merge(base, with: page.messages,
                                           liveTurnId: hilo.turno == nil ? nil : liveTurn)
            // Las entregas que viven en este teléfono (el hilo de gs es texto).
            for e in deliveries.forSession(sid, agent: agent)
            where !merged.contains(where: { $0.id == "entrega-\(e.id)" })
                && !Self.isShadowed(e, by: page.files) && !Self.leftOutByServer(e, archivos: page.files) {
                merged.append(Message(id: "entrega-\(e.id)", kind: .entrega(e)))
            }
            if merged != hilo.mensajes { hilo.mensajes = merged }
            if !delta { hilo.hasMoreBefore = page.hasMoreBefore }
            hilo.largo = page.largo
            hilo.vieneDe = page.continuesFrom
            hilo.fallo = nil
            let seqs = merged.compactMap(\.seq)
            cache.saveMeta(ThreadMeta(epoch: page.epoch, lastSeq: seqs.max(), oldestSeq: seqs.min(),
                                      hasMoreBefore: hilo.hasMoreBefore), agent, session: sid)
            if !delta { UserDefaults.standard.set(true, forKey: repairKey) }
            if let primero = merged.first(where: \.esDeUsuario), case .user(let t, _, _) = primero.kind {
                titulos.anotarSiFalta(agent, sid, desde: t)
            }
            aplicarUltimoTurno(page.lastTurn, a: hilo, de: canal)
            // Al entrar al hilo: lo votado en otra superficie se pinta y lo que quedó sin
            // mandar de aquí se vuelve a intentar.
            applyServerRatings(page.myRatings, agentID: agent, sessionID: sid)
            flushFeedback()
            if merged.isEmpty, hilo.vieneDe == nil, !page.enCurso {
                hilo.loadError = "Esta conversación está vacía o ya no existe."
            }
            guardarHilos(canal)
            EasyBitsClient.diag("[sync] \(sid): \(delta ? "delta" : "página") +\(page.messages.count) en \(Int(Date().timeIntervalSince(started) * 1000)) ms (hay \(merged.count))")
            // Con turno vivo lo nuevo llega por el SSE.
            if page.enCurso, hilo.enVuelo == nil { engancharse(hilo, de: canal) }
            return true
        } catch {
            // 404: o este gs no tiene la ruta nueva o la conversación ya no existe. La ruta
            // vieja sabe tratar los dos (y cierra la conversación si de verdad se fue).
            if case ACPClient.Fallo.remoto(let m) = error, m.contains("ya no existe") {
                EasyBitsClient.diag("[sync] \(sid): 404 en /messages; uso la ruta vieja")
                return false
            }
            EasyBitsClient.diag("[sync] no pude traer \(sid): \(error)")
            if hilo.mensajes.isEmpty { hilo.loadError = "No pude traer la conversación." }
            return true
        }
    }

    /// Lo anterior de la conversación que miras (al subir hasta arriba).
    func loadOlder() async {
        guard syncV2, let canal = canalActivo, let hilo = canal.hilo, let sid = hilo.sesionID,
              hilo.hasMoreBefore, !hilo.loadingOlder,
              let oldest = hilo.mensajes.compactMap(\.seq).min() else { return }
        hilo.loadingOlder = true
        defer { hilo.loadingOlder = false }
        do {
            guard let gs = try await asegurarSocket(canal) as? ClienteGS else { return }
            let page = try await gs.messages(sid, agentID: canal.cuenta.id, before: oldest, limit: 30)
            if let known = cache.meta(canal.cuenta.id, session: sid)?.epoch, page.epoch != known {
                await pullThread(hilo, de: canal)
                return
            }
            hilo.mensajes = ThreadMerge.merge(hilo.mensajes, with: page.messages)
            hilo.hasMoreBefore = page.hasMoreBefore
            EasyBitsClient.diag("[sync] \(sid): +\(page.messages.count) anteriores")
        } catch {
            EasyBitsClient.diag("[sync] no pude traer lo anterior de \(sid): \(error)")
        }
    }
}

// MARK: - Sync v2: la cuenta por cursor (`/me/sync`)

extension LiveAgentStore {
    private static let accountCursorKey = "me/sync"

    /// Trae lo que cambió en TODOS los agentes desde el último cursor y lo funde en las listas.
    /// `false` = no se pudo (gs viejo, sin red): quien llama usa las listas.
    @discardableResult
    func runAccountSync() async -> Bool {
        guard syncV2, let any = canalActivo ?? channels.values.first,
              let client = try? await asegurarSocket(any) as? ClienteGS else { return false }
        var cursor = cache.syncCursor(Self.accountCursorKey)
        let started = Date()
        var changed = 0
        var moved: [ClienteGS.AccountSync.Item] = []
        do {
            repeat {
                let page = try await client.syncAccount(since: cursor)
                let full = cursor == nil && !page.hasMore
                let byAgent = Dictionary(grouping: page.items, by: \.agentID)
                // La primera vez la respuesta es la lista COMPLETA de cada agente.
                let agents = full ? Set(page.agents).union(byAgent.keys) : Set(byAgent.keys)
                for agent in agents {
                    guard let canal = channels[agent] else { continue }
                    let items = byAgent[agent] ?? []
                    if full {
                        applyList(items.filter { !$0.archived }.map(\.session), to: canal)
                    } else {
                        applySyncDelta(items, to: canal)
                    }
                    for item in items where !item.archived {
                        notePreview(item)
                        // Lo que avanzó y no está en memoria: se baja en frío (abajo).
                        if canal.hilo(sesion: item.session.id) == nil, let seq = item.lastSeq,
                           seq > (cache.meta(agent, session: item.session.id)?.lastSeq ?? -1) {
                            moved.append(item)
                        }
                    }
                    changed += items.count
                }
                if let c = page.cursor { cursor = c; cache.setSyncCursor(c, for: Self.accountCursorKey) }
                if !page.hasMore { break }
            } while true
            EasyBitsClient.diag("[sync] cuenta: \(changed) conversaciones en \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            // Como Android: sólo lo que avanzó, lo más reciente primero, con tope. En frío: no
            // cuenta como uso ni desaloja lo que abriste.
            let prefetch = moved.sorted { ($0.session.updatedAt ?? .distantPast) > ($1.session.updatedAt ?? .distantPast) }
                .prefix(6)
            Task { [weak self] in
                for item in prefetch { await self?.prefetchCold(item, client: client) }
            }
            return true
        } catch {
            EasyBitsClient.diag("[sync] /me/sync falló: \(error)")
            return false
        }
    }

    /// Funde un delta en la lista de un agente: lo que cambió se reemplaza, lo nuevo entra y lo
    /// archivado sale. NO es la lista completa: lo que no vino, sigue.
    private func applySyncDelta(_ items: [ClienteGS.AccountSync.Item], to canal: AgentChannel) {
        var list = canal.remoteSessions
        for item in items {
            if let i = list.firstIndex(where: { $0.id == item.session.id }) { list[i] = item.session }
            else if !item.archived { list.append(item.session) }
        }
        let archived = Set(items.filter(\.archived).map(\.session.id))
        list.removeAll { archived.contains($0.id) }
        list.sort { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        canal.remoteSessions = list
        canal.estadoHilos = .listo
        cache.guardarLista(list, de: canal.cuenta.id)
        for item in items where !item.archived {
            if let h = canal.hilo(sesion: item.session.id) { aplicarUltimoTurno(item.session.lastTurn, a: h, de: canal) }
            else { marcarSinVerRemota(item.session, agente: canal.cuenta.id) }
        }
        // Lo archivado en otra superficie se cierra aquí, salvo lo que miras o lo que trabaja.
        for h in canal.threads where h.turno == nil {
            guard let sid = h.sesionID, archived.contains(sid), h.clave != canal.activa else { continue }
            cache.olvidarAbierta(sid, de: canal.cuenta.id)
            canal.cerrar(h)
        }
    }

    /// Baja lo nuevo de un hilo que no está en memoria y lo funde con su copia del disco.
    private func prefetchCold(_ item: ClienteGS.AccountSync.Item, client: ClienteGS) async {
        let agent = item.agentID, sid = item.session.id
        let key = "\(agent)|\(sid)"
        guard !trayendo.contains(key), channels[agent]?.hilo(sesion: sid) == nil else { return }
        trayendo.insert(key)
        defer { trayendo.remove(key) }
        let meta = cache.meta(agent, session: sid)
        let saved = cache.abierto(agent, sesion: sid) ?? []
        let after = meta?.epoch == nil ? nil : saved.compactMap(\.seq).max()
        guard var page = try? await client.messages(sid, agentID: agent, after: after) else { return }
        var base = saved
        if after != nil, page.epoch != meta?.epoch || page.hasMoreAfter {
            guard let fresh = try? await client.messages(sid, agentID: agent) else { return }
            page = fresh
            base = []
        } else if after == nil {
            base = [] // caché de antes de v2: sin `seq`, la sustituye la página
        }
        let merged = ThreadMerge.merge(base, with: page.messages)
        guard !merged.isEmpty, channels[agent]?.hilo(sesion: sid) == nil else { return }
        cache.guardarUno(agent, sesion: sid, mensajes: merged)
        let seqs = merged.compactMap(\.seq)
        cache.saveMeta(ThreadMeta(epoch: page.epoch, lastSeq: seqs.max(), oldestSeq: seqs.min(),
                                  hasMoreBefore: after == nil ? page.hasMoreBefore : (meta?.hasMoreBefore ?? false)),
                       agent, session: sid)
        vistasPrevias["\(agent)/\(sid)"] = ChatPreview.de(merged)
    }

    /// El renglón de Chats sin bajar el hilo: la vista previa que manda gs.
    private func notePreview(_ item: ClienteGS.AccountSync.Item) {
        guard let p = item.preview else { return }
        let key = "\(item.agentID)/\(item.session.id)"
        let respuestas = p.fromUser ? 0 : (vistasPrevias[key]?.replies ?? 1)
        vistasPrevias[key] = ChatPreview(text: ChatPreview.plano(DigestMessage.preview(p.text) ?? HelpersHeader.stripped(p.text)), fromUser: p.fromUser,
                                         replies: respuestas)
    }
}



// MARK: - 👍/👎 por respuesta

extension LiveAgentStore {
    /// El voto de esta cuenta sobre un turno (o una tarjeta suya): 1, -1 o 0 (sin voto).
    func rating(of turnID: String, card: Int? = nil) -> Int { feedback[Feedback.key(turnID, card: card)]?.rating ?? 0 }

    /// Vota una respuesta de la conversación que se mira. Optimista: se pinta y se guarda
    /// aquí al instante; gs se entera después (y si no puede, al volver del fondo).
    /// `rating: 0` quita el voto. El comentario sólo acompaña al 👎. `card` vota una sola
    /// tarjeta del resumen de la mañana.
    func rate(turnID: String, rating: Int, comment: String? = nil, card: Int? = nil) {
        let key = Feedback.key(turnID, card: card)
        guard let canal = canalActivo, let sid = canal.hilo?.sesionID ?? feedback[key]?.sessionID else { return }
        let clean = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = Feedback(agentID: canal.cuenta.id, sessionID: sid, turnID: turnID, rating: rating,
                         comment: rating == -1 && clean?.isEmpty == false ? clean : nil,
                         sent: false, at: Date(), card: card)
        guard !DemoData.encendido else {
            feedback[key] = rating == 0 ? nil : f
            return
        }
        feedback[key] = f
        FeedbackLedger.save(f)
        send(f)
    }

    /// Manda lo que quedó sin enviar (sin red, servidor caído, ruta aún sin desplegar).
    func flushFeedback() {
        guard !DemoData.encendido else { return }
        for f in feedback.values where !f.sent { send(f) }
    }

    /// Lo que gs dice que votaste (`myRating`, quizá desde la web). Gana lo de aquí si
    /// todavía no se manda: es más nuevo que lo que gs sabe.
    func applyServerRatings(_ ratings: [String: Int], agentID: String, sessionID: String) {
        guard !DemoData.encendido else { return }
        for (turnID, value) in ratings {
            if let local = feedback[turnID], !local.sent || local.rating == value { continue }
            let f = Feedback(agentID: agentID, sessionID: sessionID, turnID: turnID, rating: value,
                             comment: feedback[turnID]?.comment, sent: true, at: Date())
            feedback[turnID] = f
            FeedbackLedger.save(f)
        }
    }

    fileprivate func send(_ f: Feedback) {
        guard !sendingFeedback.contains(f.key), let canal = channels[f.agentID] else { return }
        sendingFeedback.insert(f.key)
        Task { [weak self] in
            guard let self else { return }
            guard let gs = try? await self.asegurarSocket(canal) as? ClienteGS else {
                self.sendingFeedback.remove(f.key); return
            }
            let outcome = await gs.rate(sessionID: f.sessionID, turnID: f.turnID, rating: f.rating, comment: f.comment, card: f.card)
            self.sendingFeedback.remove(f.key)
            // Si cambió mientras viajaba, esta respuesta ya no es la suya: sale el voto nuevo.
            guard let current = self.feedback[f.key], current.at == f.at else {
                if let next = self.feedback[f.key], !next.sent { self.send(next) }
                return
            }
            switch outcome {
            case .saved:
                if f.rating == 0 {
                    self.feedback[f.key] = nil
                    FeedbackLedger.remove(f.key)
                } else {
                    var done = current; done.sent = true
                    self.feedback[f.key] = done
                    FeedbackLedger.save(done)
                }
            case .rejected:
                // gs no reconoce ese turno en esa conversación: repetirlo no lo arregla.
                EasyBitsClient.diag("[feedback] gs rechazó el voto de \(f.turnID); se descarta")
                self.feedback[f.key] = nil
                FeedbackLedger.remove(f.key)
            case .retryLater:
                EasyBitsClient.diag("[feedback] no pude mandar el voto de \(f.turnID); se reintenta luego")
            }
        }
    }
}
