import CoreGraphics
import Shared

public enum FloatingCapsuleLayout {
    static func usesStage(style: FloatingCapsuleBackgroundStyle) -> Bool {
        CapsuleStage.Material(style: style) != nil
    }

    public static func panelSize(style: FloatingCapsuleBackgroundStyle, showsLiveTranscript: Bool) -> CGSize {
        guard usesStage(style: style) else {
            return CGSize(width: 400, height: showsLiveTranscript ? 178 : 52)
        }
        return CapsuleChoreography.stageSize
    }

    public static func bottomOffset(style: FloatingCapsuleBackgroundStyle) -> CGFloat {
        usesStage(style: style) ? 40 - CapsuleChoreography.bottomInset : 36
    }

    // The shader supplies its own moving shadow.
    public static func usesWindowShadow(style: FloatingCapsuleBackgroundStyle) -> Bool {
        !usesStage(style: style)
    }

    public static func dismissDuration(style: FloatingCapsuleBackgroundStyle, reduceMotion: Bool) -> Double {
        guard usesStage(style: style) else { return 0 }
        return CapsuleChoreography.dismissDuration(reduceMotion: reduceMotion) + 0.05
    }
}
