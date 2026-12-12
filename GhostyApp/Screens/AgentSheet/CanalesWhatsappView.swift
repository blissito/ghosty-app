import SwiftUI

/// «Canales · WhatsApp»: los números de WhatsApp Business del agente con un switch cada uno.
/// El número se conecta en la web; aquí sólo se decide si este agente lo contesta.
struct CanalesWhatsappView: View {
    let agent: Agent
    @State private var store: WhatsappNumbersStore
    /// El número que contesta otro agente y la persona quiere quitárselo.
    @State private var toTake: WhatsappNumber?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(agent: Agent) {
        self.agent = agent
        _store = State(initialValue: WhatsappNumbersStore(agentID: agent.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                BotonDeCristal(simbolo: "xmark", etiqueta: "Cerrar") { dismiss() }
                    .accessibilityIdentifier("cerrar-canales")
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)

            VStack(spacing: 4) {
                Text("WhatsApp").font(.gDisplay(18)).foregroundStyle(Color.gInk)
                Text("Elige qué números contesta \(agent.name).")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Color.gInk3)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 6)
            .padding(.horizontal, 24)

            ScrollView {
                VStack(spacing: 14) {
                    if let numbers = store.numbers {
                        if numbers.isEmpty {
                            vacio
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(numbers.enumerated()), id: \.element.id) { i, n in
                                    if i > 0 { divisor }
                                    renglon(n)
                                }
                            }
                            .background(Color.gFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            conectar(plano: true)
                        }
                    } else {
                        ProgressView().padding(.top, 40)
                    }
                    if let e = store.error {
                        Text(e).font(.system(size: 13)).foregroundStyle(Color.red).multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
            .scrollIndicators(.hidden)
        }
        .background(Color.gBg)
        .task { await store.load() }
        .confirmationDialog("¿Quitárselo?",
                            isPresented: Binding(get: { toTake != nil }, set: { if !$0 { toTake = nil } }),
                            titleVisibility: .visible,
                            presenting: toTake) { n in
            Button("Quitárselo y contestar con \(agent.name)") {
                Task { await store.set(n.id, on: true, take: true) }
            }
            .accessibilityIdentifier("wa-quitar-confirmar")
            Button("Cancelar", role: .cancel) {}
        } message: { n in
            Text("«\(n.label)» lo contesta otro agente. Si lo cambias, ese agente deja de contestarlo.")
        }
    }

    private var divisor: some View {
        Rectangle().fill(Color.gSeparator).frame(height: 0.5).padding(.leading, 56)
    }

    private func renglon(_ n: WhatsappNumber) -> some View {
        HStack(spacing: 16) {
            Image(systemName: "phone.bubble")
                .font(.system(size: 19))
                .foregroundStyle(Color.gInk2)
                .frame(width: 24)
            Toggle(isOn: Binding(get: { n.mine }, set: { on in cambiar(n, on: on) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(n.label).font(.system(size: 16)).foregroundStyle(Color.gInk).lineLimit(1)
                    if let tel = n.phoneNumber, tel != n.label {
                        Text(tel).font(.system(size: 13).monospacedDigit()).foregroundStyle(Color.gInk3)
                    }
                    if let nota = nota(n) {
                        Text(nota).font(.system(size: 12.5)).foregroundStyle(Color.gInk3).lineLimit(2)
                    }
                }
            }
            .tint(Color.gPrimary)
            .accessibilityIdentifier("wa-numero-\(n.id)")
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 16)
    }

    private func nota(_ n: WhatsappNumber) -> String? {
        if n.mine { return nil }
        if n.takenByOther { return "Lo contesta otro agente" }
        if n.recordsOnly { return "Sólo registra, no contesta" }
        return nil
    }

    private func cambiar(_ n: WhatsappNumber, on: Bool) {
        // Prenderlo cuando es de otro agente se pregunta antes: quitárselo lo deja mudo allá.
        if on && n.takenByOther { toTake = n; return }
        Task {
            if await store.set(n.id, on: on) == .taken { toTake = n }
        }
    }

    private var vacio: some View {
        VStack(spacing: 12) {
            Image(systemName: "phone.bubble")
                .font(.system(size: 34))
                .foregroundStyle(Color.gInk3)
            Text("Este agente todavía no tiene un número de WhatsApp.")
                .font(.system(size: 15))
                .foregroundStyle(Color.gInk)
                .multilineTextAlignment(.center)
            conectar(plano: false)
        }
        .padding(.top, 30)
        .padding(.horizontal, 12)
    }

    /// Con `connectUrl`, botón a Canales en la web (con sesión). Sin él (cuenta sin Sales), sólo
    /// texto neutro: la web mandaría a comprar fuera de la tienda (guía 3.1.1 de Apple).
    @ViewBuilder private func conectar(plano: Bool) -> some View {
        if let u = store.connectUrl {
            botonConectar(u, plano: plano)
        } else {
            Text("Conecta tu número de WhatsApp Business desde ghosty.studio.")
                .font(.system(size: 13))
                .foregroundStyle(Color.gInk3)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("wa-conectar-texto")
        }
    }

    private func botonConectar(_ u: URL, plano: Bool) -> some View {
        Button {
            WebLink.open(u, with: openURL)
        } label: {
            Text(plano ? "Conectar otro número en la web" : "Conectar un número en la web")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(plano ? Color.gPrimary : .white)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(plano ? Color.clear : Color.gPrimary, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("wa-conectar-web")
    }
}
