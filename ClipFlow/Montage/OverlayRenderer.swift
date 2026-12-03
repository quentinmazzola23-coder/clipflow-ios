//
//  OverlayRenderer.swift
//  ClipFlow
//
//  Construction des calques de texte et d'image. Seuls ces calques sont
//  rasterises sur fond transparent avant leur composition avec la video.
//

import UIKit

enum OverlayRenderer {
    static func makeLayer(_ overlay: ResolvedOverlay, renderSize: CGSize) -> CALayer? {
        switch overlay.kind {
        case .image:
            return makeImageLayer(overlay, renderSize: renderSize)
        case .text:
            return makeTextLayer(overlay, renderSize: renderSize)
        }
    }

    private static func makeImageLayer(_ overlay: ResolvedOverlay,
                                       renderSize: CGSize) -> CALayer? {
        guard let url = overlay.imageURL,
              let data = try? Data(contentsOf: url),
              let image = UIImage(data: data) else { return nil }

        let width = renderSize.width * CGFloat(overlay.relativeWidth)
        // Le rapport d'origine est CONSERVÉ : une image déformée trahirait
        // un logo, et l'utilisateur n'a réglé qu'une largeur.
        let ratio = image.size.height / max(image.size.width, 1)
        let height = width * ratio

        let layer = CALayer()
        layer.contents = image.cgImage
        layer.contentsGravity = .resizeAspect
        layer.frame = frame(width: width, height: height,
                            overlay: overlay, renderSize: renderSize)
        layer.isOpaque = false
        layer.opacity = Float(overlay.opacity)
        return layer
    }

    private static func makeTextLayer(_ overlay: ResolvedOverlay,
                                      renderSize: CGSize) -> CALayer? {
        let trimmed = overlay.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // La largeur relative pilote la TAILLE DE POLICE : c'est ce que le
        // curseur de taille règle, et ça reste lisible quelle que soit la
        // définition de sortie.
        let fontSize = renderSize.width * CGFloat(overlay.relativeWidth) * 0.22
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
        ]
        let measured = (trimmed as NSString).size(withAttributes: attributes)

        let layer = CATextLayer()
        layer.string = NSAttributedString(string: trimmed, attributes: attributes)
        layer.alignmentMode = .center
        layer.isWrapped = false
        // Échelle 1 : la composition rend déjà en pixels vidéo, pas en points
        // d'écran. Reprendre l'échelle de l'écran doublerait la résolution du
        // texte sur un appareil Retina et le rendrait flou après remise à
        // l'échelle.
        layer.contentsScale = 1
        layer.frame = frame(width: measured.width, height: measured.height,
                            overlay: overlay, renderSize: renderSize)
        layer.opacity = Float(overlay.opacity)
        return layer
    }

    /// Cadre centré sur la position relative, exprimé dans le repère vidéo.
    ///
    /// Core Animation a son origine EN BAS À GAUCHE alors que l'utilisateur
    /// place son incrustation dans un repère d'écran (origine en haut) : la
    /// coordonnée verticale est retournée ici, une fois pour toutes.
    private static func frame(width: CGFloat, height: CGFloat,
                              overlay: ResolvedOverlay, renderSize: CGSize) -> CGRect {
        let centerX = renderSize.width * CGFloat(overlay.centerX)
        let centerY = renderSize.height * (1 - CGFloat(overlay.centerY))
        return CGRect(x: centerX - width / 2, y: centerY - height / 2,
                      width: width, height: height)
    }
}
