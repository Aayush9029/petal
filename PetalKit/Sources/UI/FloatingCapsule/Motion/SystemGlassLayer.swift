import SwiftUI

@available(macOS 26.0, *)
struct SystemGlassLayer: View {
    let frame: CapsuleFrame
    let size: CGSize
    var light = CapsuleLight()

    @Namespace private var namespace

    private static let library = ShaderLibrary.bundle(.module)
    private static let mergeSpacing: CGFloat = 6

    var body: some View {
        ZStack(alignment: .topLeading) {
            diffusionHalo(frame.outline)
            stopHalo(frame.secondary)
            dangerHalo(frame.outline)

            GlassEffectContainer(spacing: Self.mergeSpacing) {
                ZStack(alignment: .topLeading) {
                    glass(
                        frame.outline,
                        loft: frame.loft,
                        tint: .white.opacity(0.10 * frame.diffusion + 0.14 * frame.transcribeHover)
                    )
                        .glassEffectID("pill", in: namespace)

                    if frame.secondary.size.width > 0 {
                        glass(frame.secondary, tint: .red.opacity(0.62 * frame.stopHover))
                            .glassEffectID("secondary", in: namespace)
                            .glassEffectUnion(id: frame.isDismissing ? "pill" : "secondary", namespace: namespace)
                            .glassEffectTransition(.matchedGeometry)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
            }

            Rectangle()
                .fill(.black)
                .frame(width: size.width, height: size.height)
                .colorEffect(glints)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .opacity(frame.visibility)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func glass(_ blob: CapsuleFrame.Blob, loft: CGFloat = 0, tint: Color) -> some View {
        Color.clear
            .frame(width: max(blob.size.width, 0), height: max(blob.size.height, 0))
            .glassEffect(.regular.tint(tint), in: Squircle(loft: loft))
            .position(blob.center)
    }

    @ViewBuilder
    private func diffusionHalo(_ blob: CapsuleFrame.Blob) -> some View {
        if frame.diffusion > 0.01 {
            Squircle(loft: frame.loft)
                .fill(.white.opacity(0.22 * frame.diffusion))
                .frame(
                    width: blob.size.width + 10 * frame.diffusion,
                    height: blob.size.height + 10 * frame.diffusion
                )
                .blur(radius: 4 + 8 * frame.diffusion)
                .position(blob.center)
        }
    }

    @ViewBuilder
    private func dangerHalo(_ blob: CapsuleFrame.Blob) -> some View {
        if frame.danger > 0.01 {
            Squircle(loft: frame.loft)
                .stroke(.red.opacity(0.75 * frame.danger), lineWidth: 2)
                .frame(width: blob.size.width + 2, height: blob.size.height + 2)
                .blur(radius: 1.5)
                .position(blob.center)
        }
    }

    @ViewBuilder
    private func stopHalo(_ blob: CapsuleFrame.Blob) -> some View {
        if frame.stopHover > 0.01, blob.size.width > 0 {
            Squircle()
                .fill(.red.opacity(0.08 * frame.stopHover))
                .frame(width: blob.size.width + 4, height: blob.size.height + 4)
                .blur(radius: 5)
                .position(blob.center)
        }
    }

    private var glints: Shader {
        let scale = Float(CapsuleChoreography.shaderScale)
        return Self.library.petalGlassGlints(
            Self.shape(frame.pill),
            Self.shape(frame.secondary),
            .float4(scale, 20 * scale, Float(1 - 0.6 * frame.diffusion), 0),
            .float4(Float(light.time), Float(light.level), Float(frame.danger), Float(light.strength)),
            .float(Float(frame.loft))
        )
    }

    private static func shape(_ blob: CapsuleFrame.Blob) -> Shader.Argument {
        .float4(
            Float(blob.center.x),
            Float(blob.center.y),
            Float(blob.size.width / 2),
            Float(blob.size.height / 2)
        )
    }
}
