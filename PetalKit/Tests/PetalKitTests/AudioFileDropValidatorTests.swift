import CustomDump
import Foundation
import Shared
import Testing

@Suite("Audio file drop validation")
struct AudioFileDropValidatorTests {
    @Test
    func validatesSingleSupportedFileAndRejectsMultipleOrUnsupportedFiles() {
        let m4a = URL(fileURLWithPath: "/tmp/message.m4a")
        let wav = URL(fileURLWithPath: "/tmp/one.wav")
        let txt = URL(fileURLWithPath: "/tmp/notes.txt")

        expectNoDifference(AudioFileDropValidator.validate([m4a]), .accepted(m4a))
        expectNoDifference(AudioFileDropValidator.validate([m4a, wav]).rejected, .multipleFiles)
        expectNoDifference(AudioFileDropValidator.validate([txt]).rejected, .unsupportedFile)
    }
}
