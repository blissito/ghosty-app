import SwiftUI

/// Una línea de «Actividad»: algo que pasó mientras no mirabas.
struct ActivityItem: Identifiable {
    enum Kind { case permission, reply, delivery, factory, notice, task }
    let id: String
    let kind: Kind
    /// `nil` sólo en los pedidos de la Fábrica: son del espacio, no de un agente.
    let agent: Agent?
    let sessionID: String?
    let title: String
    let detail: String
    let date: Date
    /// El icono de la entrega (SF Symbol); las demás llevan la cara del agente.
    var symbol: String?
    /// El pedido de la Fábrica que espera tu decisión (firmar, decidir, mergear).
    var factoryRoute: FactoryRoute?
    /// El aviso guardado en gs (historial de push). Tocarlo hace lo mismo que tocar el push.
    var notice: NoticeItem?
    /// Pendiente según gs (ventas urgentes sin atender): va arriba con su marca.
    var pending = false
    /// Una tarea en curso con pasos contados (subagentes): se pinta su barra.
    var progress: (done: Int, total: Int)?
}

/// Lo que va en «Actividad», sacado del estado que YA tiene el teléfono.
///
/// ⚠️ `/me/events` sólo avisa «algo cambió» y no guarda nada, así que aquí no hay
/// historial: es una foto de ahora — permisos esperando, respuestas sin ver y lo que los
/// agentes entregaron en la última semana. Sale de las mismas filas que pinta Chats
/// (`ChatsView.rows`) para que las dos pantallas nunca se contradigan.
@MainActor
enum ActivityFeed {
    /// Hasta dónde mirar las entregas hacia atrás.
    static let deliveryWindow: TimeInterval = 7 * 86_400

    struct Sections {
        var waiting: [ActivityItem] = []
        var replies: [ActivityItem] = []
        var deliveries: [ActivityItem] = []
        /// Los push de los últimos 30 días que ya no esperan nada (`NoticeHistory`).
        var history: [ActivityItem] = []
        /// Lo que los agentes traen entre manos (Tareas `working`/`upcoming`): «En curso» de «Hoy».
        var working: [ActivityItem] = []
        /// Cuántos avisos de gs siguen pendientes, sin contar permisos (ésos ya están en `waiting`).
        var serverPending = 0
        var isEmpty: Bool {
            waiting.isEmpty && replies.isEmpty && deliveries.isEmpty && history.isEmpty && working.isEmpty
        }
        /// «Te llegó» de «Hoy»: respuestas sin ver y lo entregado en las últimas 24 h. No espera
        /// nada de ti (un video que encargaste no «te necesita»: te lo entregan; bliss, 14-dic).
        var arrived: [ActivityItem] {
            let day = Date().addingTimeInterval(-86_400)
            return (replies + deliveries.filter { $0.date > day }).sorted { $0.date > $1.date }
        }
        /// Las entregas más viejas que no caben en «Te llegó».
        var olderDeliveries: [ActivityItem] {
            let day = Date().addingTimeInterval(-86_400)
            return deliveries.filter { $0.date <= day }
        }
        /// Algo se frena sin ti (permiso, decisión, venta): sólo entonces la tarjeta va en ámbar.
        var blocks: Bool { !waiting.isEmpty }

        /// «1 espera tu permiso · 6 te contestaron · 1 entrega», sin las partes en cero.
        var verbs: [String] {
            let permissions = waiting.filter { $0.kind == .permission }.count
            let decisions = waiting.count - permissions
            let delivered = arrived.filter { $0.kind == .delivery }.count
            var parts: [String] = []
            if permissions > 0 { parts.append("\(permissions) \(permissions == 1 ? "espera" : "esperan") tu permiso") }
            if decisions > 0 { parts.append("\(decisions) por decidir") }
            if !replies.isEmpty { parts.append("\(replies.count) te \(replies.count == 1 ? "contestó" : "contestaron")") }
            if delivered > 0 { parts.append("\(delivered) \(delivered == 1 ? "entrega" : "entregas")") }
            return parts
        }
        /// El número de la campanita: lo que te espera en vivo + lo pendiente en gs. Las
        /// entregas y el historial no cuentan, no tienen «leído».
        var attentionCount: Int { waiting.filter { !$0.pending }.count + replies.count + serverPending }
        var needsAttention: Bool { attentionCount > 0 }
    }

    static func sections(_ store: LiveAgentStore, now: Date = Date()) -> Sections {
        var s = Sections()
        for row in ChatsView.rows(store) {
            if let ask = permission(row) {
                s.waiting.append(ActivityItem(id: "p-\(row.id)", kind: .permission, agent: row.agent,
                                              sessionID: row.session, title: row.title, detail: ask, date: row.date))
            } else if row.unreadCount > 0 {
                let text = row.preview.map { $0.fromUser ? "Tú: \($0.text)" : $0.text } ?? "Te contestó"
                s.replies.append(ActivityItem(id: "r-\(row.id)", kind: .reply, agent: row.agent,
                                              sessionID: row.session, title: row.title, detail: text, date: row.date))
            }
        }
        // Los pedidos de la Fábrica que te toca decidir también te esperan.
        for space in FactoryStore.shared.spaces {
            for run in space.runs where run.needsYou {
                s.waiting.append(ActivityItem(id: "f-\(space.slug)-\(run.id)", kind: .factory, agent: nil,
                                              sessionID: nil, title: run.title, detail: factoryAsk(run),
                                              date: run.updated ?? .distantPast,
                                              factoryRoute: FactoryRoute(slug: space.slug, id: run.id)))
            }
        }
        s.waiting.sort { $0.date > $1.date }
        s.replies.sort { $0.date > $1.date }

        let agents = Dictionary(store.agents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        // El historial de push de gs. Lo pendiente sube a «Te espera», debajo de lo vivo;
        // los permisos pendientes NO se repiten: el feed en vivo ya los trae.
        let history = NoticeHistory.shared
        s.serverPending = history.pendingNonPermission
        for n in history.items {
            let agent = n.agentID.flatMap { agents[$0] }
            // Una respuesta trae de título el nombre del agente y el tema en la 1a línea del cuerpo:
            // en la lista todas decían «Ghosty Horeca». Arriba va el tema; abajo, quién y qué dijo.
            // Sólo si el título ES el agente: el brief («☀️ Brief de la mañana») ya dice qué es.
            var title = n.title
            var detail = n.body.isEmpty ? (agent?.name ?? "") : n.body
            if n.kind == "reply", agent?.name == n.title, let cut = n.body.firstIndex(of: "\n") {
                let topic = n.body[..<cut].trimmingCharacters(in: .whitespaces)
                let text = n.body[n.body.index(after: cut)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !topic.isEmpty {
                    title = topic
                    detail = "\(n.title) · \(text)"
                }
            }
            let item = ActivityItem(id: "n-\(n.id)", kind: .notice, agent: agent, sessionID: n.sessionID,
                                    title: title, detail: detail,
                                    date: n.date,
                                    // Una respuesta de un agente conocido lleva su cara; lo demás, su símbolo.
                                    symbol: n.kind == "reply" && agent != nil ? nil : n.symbol,
                                    notice: n, pending: n.pending)
            if n.pending {
                if n.kind != "permission" { s.waiting.append(item) }
            } else {
                s.history.append(item)
            }
        }
        // Lo que llegó en vivo y lo de la cuenta pueden ser LA MISMA entrega con dos ids
        // distintos (la de la cuenta trae el id del archivo): se juntan por agente,
        // conversación y título.
        var seen = Set<String>()
        let recent = (store.deliveries.deliveries + store.accountFiles)
            .filter { $0.isGenerated && now.timeIntervalSince($0.receivedAt) < deliveryWindow }
            .sorted { $0.receivedAt > $1.receivedAt }
        for d in recent {
            guard let agent = agents[d.agentID],
                  seen.insert("\(d.agentID)/\(d.sessionID ?? "")/\(d.title)").inserted else { continue }
            s.deliveries.append(ActivityItem(id: "d-\(d.id)", kind: .delivery, agent: agent,
                                             sessionID: d.sessionID, title: d.title,
                                             detail: "\(d.label) · \(agent.name)", date: d.receivedAt,
                                             symbol: d.icon))
        }
        s.working = working(agents: store.agents)
        return s
    }

    /// Los agentes cuyas tareas entran a «En curso». En demo todos comparten la misma lista
    /// falsa: con uno basta para no repetirla.
    static func taskAgents(_ store: LiveAgentStore) -> [Agent] {
        DemoData.encendido ? Array(store.agents.prefix(1)) : store.agents
    }

    /// Las tareas que se mueven o vienen (`AgentTasksStore`), de todos los agentes. Lo que te
    /// necesita NO entra aquí: eso ya llega por permisos y avisos, y se contaría doble.
    private static func working(agents: [Agent]) -> [ActivityItem] {
        let tasks = AgentTasksStore.shared
        var out: [ActivityItem] = []
        for agent in agents {
            for t in tasks.items(for: agent.id) where t.status == .working || t.status == .upcoming {
                var detail = t.detail ?? (t.status == .working ? "Trabajando" : "")
                if let due = t.dueAt, t.status == .upcoming {
                    detail = "\(ChatsView.timeLabel(due, now: Date()))" + (detail.isEmpty ? "" : " · \(detail)")
                }
                if agents.count > 1 || DemoData.encendido { detail = detail.isEmpty ? agent.name : "\(agent.name) · \(detail)" }
                var item = ActivityItem(id: "t-\(agent.id)-\(t.id)", kind: .task, agent: agent,
                                        sessionID: t.sessionID, title: t.title, detail: detail,
                                        date: t.updatedAt ?? t.dueAt ?? .distantPast,
                                        symbol: t.status == .working ? "circle.dotted" : "calendar")
                item.progress = t.progress
                out.append(item)
            }
        }
        // Lo que corre primero; luego lo que viene, por fecha.
        return out.sorted { a, b in
            let wa = a.symbol == "circle.dotted", wb = b.symbol == "circle.dotted"
            if wa != wb { return wa }
            return a.date > b.date
        }
    }

    /// Pide las Tareas de todos los agentes a la vez (al abrir «Hoy» y al jalar para recargar).
    static func refreshTasks(_ store: LiveAgentStore) async {
        let ids = taskAgents(store).map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await AgentTasksStore.shared.refresh(id) } }
        }
    }

    /// El brief de HOY, si llegó: su aviso guardado y el encabezado en un renglón
    /// («**2 cosas en curso y 1 que te necesita**» → sin asteriscos).
    static func todayBrief(now: Date = Date()) -> (notice: NoticeItem, headline: String)? {
        guard let n = NoticeHistory.shared.items.first(where: {
            ($0.title.contains(DigestMessage.label) || $0.body.contains(DigestMessage.label))
                && Calendar.current.isDate($0.date, inSameDayAs: now)
        }) else { return nil }
        let line = n.body.components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.contains(DigestMessage.label) && !$0.hasPrefix("---") && !$0.hasPrefix("```") }
        return (n, line ?? "Tu brief de hoy")
    }

    /// Lo que el pedido te pide, en una línea.
    static func factoryAsk(_ run: FactoryRun) -> String {
        switch run.stage {
        case .planReview: "Firma el plan v\(run.planVersion)"
        case .escalated: "@check frenó: toca decidir (¿Qué hago?)"
        case .prReview: run.prNumber.map { "Mergea el PR \($0)" } ?? "Mergea el PR"
        default: run.stage.label
        }
    }

    private static func permission(_ row: ChatsView.ChatRow) -> String? {
        switch row.kind {
        case .open(let thread):
            return thread.pendingPermission.map { $0.question.isEmpty ? "Espera tu permiso" : $0.question }
        case .saved(let session):
            return session.pendingPermission
        }
    }
}

/// La campanita de Chats: el número de lo que te espera (en vivo + pendiente en gs).
struct ActivityBell: View {
    let store: LiveAgentStore
    @Binding var isPresented: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let count = ActivityFeed.sections(store).attentionCount
        let attention = count > 0
        Button { isPresented = true } label: {
            Image(systemName: "bell")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.gInk)
                .symbolEffect(.bounce, value: reduceMotion ? false : attention)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .cristalCircular()
                .overlay(alignment: .topTrailing) {
                    if attention {
                        Text(count > 99 ? "99+" : "\(count)")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Color.gPrimary, in: Capsule())
                            .overlay(Capsule().stroke(Color.gBg, lineWidth: 1.5))
                            .offset(x: -4, y: 5)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: count)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attention ? "Avisos, \(count) pendientes" : "Avisos")
        .accessibilityIdentifier("chats-actividad")
        // El número sale de gs desde que se pinta Chats, no sólo al abrir la hoja.
        .task { await NoticeHistory.shared.refresh() }
    }
}

/// «Hoy»: un solo lugar para lo que espera tu respuesta, lo que te llegó, lo que tus agentes traen entre manos y lo que
/// te avisaron (antes «Avisos», más el brief y las Tareas de cada agente; idea del 14-dic,
/// inspirada en el tablero de Muse). Tocar una línea cierra la hoja y la abre igual que el push;
/// abrir la hoja no marca nada como leído.
struct TodaySheet: View {
    let store: LiveAgentStore
    /// Se eligió una línea: quien presenta cierra la hoja y entra al hilo.
    var onOpen: (ActivityItem) -> Void

    enum Filter: String, CaseIterable { case all, waiting, working }
    @State private var filter: Filter = .all

    var body: some View {
        let s = ActivityFeed.sections(store)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header(s)
                if s.isEmpty {
                    emptyState
                } else {
                    chips(s)
                    switch filter {
                    case .all:
                        section("Esperan tu respuesta", s.waiting)
                        section("Te llegó", s.arrived)
                        section("En curso", s.working)
                        // Los avisos antes que las entregas: con muchos archivos, el brief y los
                        // avisos de Ventas quedaban hasta abajo y nadie los encontraba (Mariana, 19-nov).
                        // Como el Centro de notificaciones: partido por día (Brenda, 6-dic).
                        ForEach(Self.byDay(s.history), id: \.title) { day in
                            section(day.title, day.items)
                        }
                        section("Entregas anteriores", s.olderDeliveries)
                    case .waiting:
                        if s.waiting.isEmpty { quiet("Nada espera tu respuesta.") }
                        section("Esperan tu respuesta", s.waiting)
                    case .working:
                        if s.working.isEmpty { quiet("Tus agentes no traen nada en curso.") }
                        section("En curso", s.working)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.screenH)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(Color.gBg)
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: filter)
        .accessibilityIdentifier("hoja-actividad")
        .task {
            async let notices: Void = NoticeHistory.shared.refresh()
            async let tasks: Void = ActivityFeed.refreshTasks(store)
            _ = await (notices, tasks)
        }
        .refreshable {
            async let notices: Void = NoticeHistory.shared.refresh()
            async let tasks: Void = ActivityFeed.refreshTasks(store)
            _ = await (notices, tasks)
        }
    }

    /// La fecha chica, «Hoy» en grande y un renglón: el brief de hoy si llegó, si no la cuenta.
    private func header(_ s: ActivityFeed.Sections) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.longDate(Date()))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.gInk3)
            Text("Hoy")
                .font(.system(size: 34, weight: .bold))
                .tracking(-0.6)
                .foregroundStyle(Color.gInk)
            if let brief = ActivityFeed.todayBrief() {
                Button {
                    onOpen(ActivityItem(id: "n-\(brief.notice.id)", kind: .notice, agent: nil,
                                        sessionID: brief.notice.sessionID, title: brief.notice.title,
                                        detail: brief.headline, date: brief.notice.date, notice: brief.notice))
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "sun.max.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.gAmberInk)
                        Text(brief.headline)
                            .font(.system(size: 16))
                            .foregroundStyle(Color.gInk2)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.gInk3)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("hoy-brief")
            } else if !s.isEmpty {
                Text(Self.summary(s))
                    .font(.system(size: 16))
                    .foregroundStyle(Color.gInk2)
            }
        }
        .padding(.top, 18)
    }

    /// «1 espera tu permiso · 6 te contestaron · 3 en curso», sin las partes en cero.
    static func summary(_ s: ActivityFeed.Sections) -> String {
        var parts = s.verbs
        if !s.working.isEmpty { parts.append("\(s.working.count) en curso") }
        return parts.isEmpty ? "Todo al día." : parts.joined(separator: " · ")
    }

    static func longDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.dateFormat = "EEEE d 'de' MMMM"
        return f.string(from: d).capitalized(with: Locale(identifier: "es_MX"))
    }

    /// Todo · Esperan respuesta · En curso, con su número (como el «All 10 · Needs you 5» de Muse).
    private func chips(_ s: ActivityFeed.Sections) -> some View {
        HStack(spacing: 8) {
            chip(.all, "Todo", s.waiting.count + s.arrived.count + s.working.count)
            chip(.waiting, "Esperan respuesta", s.waiting.count)
            chip(.working, "En curso", s.working.count)
        }
    }

    private func chip(_ f: Filter, _ title: String, _ count: Int) -> some View {
        let on = filter == f
        return Button { filter = f } label: {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 14, weight: .semibold))
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(on ? Color.white.opacity(0.7) : Color.gInk3)
                }
            }
            .foregroundStyle(on ? Color.white : Color.gInk)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(on ? Color.gInk : Color.gCard, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("hoy-chip-\(f.rawValue)")
    }

    private func quiet(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundStyle(Color.gInk3)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
    }

    /// «Hoy», «Ayer» y luego «jueves 3 de diciembre», en el orden en que llegan (más nuevo arriba).
    static func byDay(_ items: [ActivityItem], now: Date = Date()) -> [(title: String, items: [ActivityItem])] {
        let cal = Calendar.current
        var days: [(title: String, items: [ActivityItem])] = []
        for item in items.sorted(by: { $0.date > $1.date }) {
            let title = dayTitle(item.date, cal: cal, now: now)
            if let i = days.firstIndex(where: { $0.title == title }) {
                days[i].items.append(item)
            } else {
                days.append((title, [item]))
            }
        }
        return days
    }

    private static func dayTitle(_ d: Date, cal: Calendar, now: Date) -> String {
        if cal.isDate(d, inSameDayAs: now) { return "Hoy" }
        if let ayer = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: ayer) { return "Ayer" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.dateFormat = "EEEE d 'de' MMMM"
        return f.string(from: d).capitalized(with: Locale(identifier: "es_MX"))
    }

    /// La hora a la derecha, como iOS: «ahora», «hace 5 min», «hace 3 h»; lo de antes, la hora o la fecha.
    static func relativeTime(_ d: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(d)
        if s < 60 { return "ahora" }
        if s < 3_600 { return "hace \(Int(s / 60)) min" }
        if s < 6 * 3_600 { return "hace \(Int(s / 3_600)) h" }
        return ChatsView.timeLabel(d, now: now)
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [ActivityItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.gInk2)
                    .padding(.leading, 4)
                // Una tarjeta sólida por grupo, con las filas separadas por una línea fina.
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                        if i > 0 {
                            Rectangle().fill(Color.gHairline).frame(height: 0.5).padding(.leading, 64)
                        }
                        Button { onOpen(item) } label: { row(item) }
                            .buttonStyle(.plain)
                            .disabled(item.sessionID == nil && item.factoryRoute == nil && item.notice == nil)
                            .accessibilityIdentifier("actividad-\(item.id)")
                    }
                }
                .background(Color.gCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private func row(_ item: ActivityItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            leading(item)
                .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.gInk)
                        .lineLimit(1)
                    if item.pending {
                        Text("Pendiente")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.gAmberInk)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.gAmberTint, in: Capsule())
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if item.date > .distantPast, item.kind != .task {
                        Text(Self.relativeTime(item.date))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Color.gInk3)
                            .fixedSize()
                    }
                }
                if !item.detail.isEmpty {
                    Text(item.detail)
                        .font(.system(size: 14))
                        .foregroundStyle(item.kind == .permission ? Color.gDangerInk
                                         : item.kind == .factory || item.notice?.urgent == true ? Color.gAmberInk
                                         : Color.gInk3)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                if let p = item.progress {
                    ProgressView(value: Double(p.done), total: Double(p.total))
                        .tint(Color.gPrimary)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func leading(_ item: ActivityItem) -> some View {
        if item.notice?.kind == "venta" {
            // Una venta cerrada: el ícono de dinero, en verde.
            Image(systemName: "dollarsign.circle.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.gGreenInk)
                .frame(width: 38, height: 38)
                .background(Color.gGreenTint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else if let symbol = item.symbol {
            // Lo urgente de ventas, en el ámbar de «te toca»; lo demás, en la marca.
            let urgent = item.pending || item.notice?.urgent == true
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(urgent ? Color.gAmberInk : Color.gPrimary)
                .frame(width: 38, height: 38)
                .background(urgent ? Color.gAmberTint : Color.gPrimaryRing,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else if item.kind == .factory {
            // El ícono de la pestaña Fábrica, en el ámbar de «te toca».
            GhostyIcons.fabrica.dibujo(.gAmberInk, size: 20)
                .frame(width: 38, height: 38)
                .background(Color.gAmberTint, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else if let agent = item.agent {
            GhostyMascot(tone: agent.tone, color: agent.color, height: 36)
                .overlay(alignment: .bottomTrailing) {
                    if item.kind == .permission {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 17, height: 17)
                            .background(Color.gDangerInk, in: Circle())
                            .overlay(Circle().stroke(Color.gCard, lineWidth: 1.5))
                    }
                }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "bell")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(Color.gInk3)
            Text("Todo al día")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.gInk)
            Text("Aquí verás lo que tus agentes te pidan, lo que traen en curso y cada aviso de los últimos 30 días.")
                .font(.system(size: 14))
                .foregroundStyle(Color.gInk3)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}

/// La tarjeta de arriba de Chats, en una sola fila (Brenda, 14-dic), con verbos concretos en vez
/// de «te necesitan» (bliss, 14-dic): «1 espera tu permiso · 6 te contestaron · Ver ›».
/// Ámbar con «!» sólo si algo se frena sin ti; si sólo te llegaron cosas, en el lila de la marca.
/// Sale cuando la campanita tiene número (`attentionCount`), para que nunca se contradigan.
struct AttentionCard: View {
    let store: LiveAgentStore
    var onReview: () -> Void

    var body: some View {
        let s = ActivityFeed.sections(store)
        if s.attentionCount > 0 {
            let text = s.verbs.isEmpty ? "Tienes avisos nuevos" : s.verbs.joined(separator: " · ")
            let ink = s.blocks ? Color.gAmberInk : Color.gPrimary
            Button(action: onReview) {
                HStack(spacing: 10) {
                    Image(systemName: s.blocks ? "exclamationmark" : "tray.full.fill")
                        .font(.system(size: s.blocks ? 13 : 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(ink, in: Circle())
                    Text(text)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.gInk)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 3) {
                        Text("Ver")
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.gInk)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(Color.gCard, in: Capsule())
                    .fixedSize()
                }
                .padding(.leading, 10)
                .padding(.trailing, 8)
                .frame(minHeight: 48)
                .background(s.blocks ? Color.gAmberTint : Color.gPrimaryTint,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.list, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(text). Ver")
            .accessibilityIdentifier("chats-revisar")
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}
