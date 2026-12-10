import SwiftUI

/// Carga los PNG de la mascota funcione donde funcione: con SwiftPM salen de
/// `Bundle.module`, dentro de la app de Xcode salen de `Bundle.main`.
enum GhostyAssets {
    static var bundle: Bundle {
        #if SWIFT_PACKAGE
        return .module
        #else
        return .main
        #endif
    }
}

/// Un fantasma del tono que le toque, con la proporción del logo (120×144).
struct GhostyMascot: View {
    let tone: AgentTone
    /// El color que manda gs (#rrggbb), el mismo de la web. Con él se dibuja la flama vectorial
    /// (`flame-*`, la de `AgentAvatar` de gs) con ese cuerpo; sin él, el PNG del tono.
    var color: String? = nil
    var height: CGFloat

    var body: some View {
        if let body = Color(agentHex: color) {
            // Mismo dibujo que /c: cuerpo teñido, ojos y lentes fijos (13 × 15 del viewBox).
            ZStack {
                Image("flame-body", bundle: GhostyAssets.bundle).resizable().renderingMode(.template)
                    .foregroundStyle(body)
                Image("flame-eyes", bundle: GhostyAssets.bundle).resizable()
                Image("flame-glasses", bundle: GhostyAssets.bundle).resizable()
            }
            .aspectRatio(13.0 / 15.0, contentMode: .fit)
            .frame(height: height)
        } else {
            Image(tone.assetName, bundle: GhostyAssets.bundle)
                .resizable()
                .interpolation(.high)
                .aspectRatio(120.0 / 144.0, contentMode: .fit)
                .frame(height: height)
        }
    }
}

extension Color {
    /// `#rrggbb` → Color. nil si falta o no es un hex válido (entonces manda el tono).
    init?(agentHex hex: String?) {
        guard let hex, hex.hasPrefix("#"), hex.count == 7, let n = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(hex: n)
    }
}

/// El avatar redondo del agente (barra de pestañas, cabecera, hojas).
///
/// Los tres tonos usan el mismo fantasma (el retrato `ghosty-avatar` estaba defectuoso); los otros
/// tonos no tienen retrato todavía, así que va su fantasma completo sobre blanco.
struct AgentAvatar: View {
    let tone: AgentTone
    /// El color de gs (#rrggbb); ver `GhostyMascot.color`.
    var color: String? = nil
    var size: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(Color.white)
            // ⚠️ El MISMO fantasma para los tres tonos. El lila usaba `ghosty-avatar`, un PNG
            // de 128 px borroso, recortado y con una mancha blanca: en la lista de Chats se
            // veía más grande y defectuoso junto a los demás (2026-09-29).
            GhostyMascot(tone: tone, color: color, height: size * 0.66)
                .offset(y: size * 0.04)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}
