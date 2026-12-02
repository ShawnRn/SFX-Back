import CoreAudio
import Foundation

struct CoreAudioStatus: LocalizedError {
    let code: OSStatus
    let operation: String

    var errorDescription: String? {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: code).bigEndian) { Array($0) }
        let status = bytes.allSatisfy { (32...126).contains($0) }
            ? "\(code) / \(String(decoding: bytes, as: UTF8.self))"
            : String(code)
        return "\(operation)失败（\(status)）。"
    }
}

func checkAudioStatus(_ status: OSStatus, operation: String) throws {
    guard status == noErr else {
        throw CoreAudioStatus(code: status, operation: operation)
    }
}

func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
}
