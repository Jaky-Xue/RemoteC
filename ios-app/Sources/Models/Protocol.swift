import Foundation
import UIKit

/// Binary protocol constants matching server/udp_streamer.py byte-for-byte.
enum RCPacketType: UInt8 {
    case videoConfig   = 0x01
    case videoSlice    = 0x02
    case videoFrame    = 0x03
    case fecShard      = 0x04

    case hello         = 0x10
    case pong          = 0x11
    case requestIDR    = 0x12
    case switchMonitor = 0x13
    case udpBind       = 0x14
    case udpBound      = 0x15
    case streamOptions = 0x16
    case clientStats   = 0x17

    case mouseAbs      = 0x20
    case mouseButton   = 0x21
    case mouseWheel    = 0x22
    case key           = 0x23
    case hotkey        = 0x24
    case unicodeText   = 0x25
    case mouseRel      = 0x26
}

enum MouseButton: UInt8 {
    case left = 0
    case right = 1
    case middle = 2
}

enum MouseAction: UInt8 {
    case down = 0
    case up = 1
    case click = 2
    case doubleClick = 3
}

enum KeyAction: UInt8 {
    case down = 0
    case up = 1
    case tap = 2
}

struct VideoConfigPacket {
    let isHEVC: Bool
    let width: UInt16
    let height: UInt16
    let parameterSets: [Data]
}

struct FECShardPacket {
    let isKeyframe: Bool
    let isHEVC: Bool
    let frameId: UInt32
    let shardIndex: Int
    let dataShards: Int
    let parityShards: Int
    let width: UInt16
    let height: UInt16
    let originalLen: Int
    let shardSize: Int
    let ptsUs: UInt64
    let payload: Data
}

struct VideoSliceHeader {
    let isKeyframe: Bool
    let isHEVC: Bool
    let frameId: UInt32
    let chunkIndex: UInt16
    let chunkCount: UInt16
    let width: UInt16
    let height: UInt16
    let ptsUs: UInt64
    let payload: Data
}

enum RCProtocol {
    static func buildHello(
        sessionId: UInt32,
        codecId: UInt8,
        maxWidth: UInt16,
        fps: UInt8,
        quality: UInt8,
        clientTsUs: UInt64
    ) -> Data {
        var data = Data(capacity: 18)
        data.append(RCPacketType.hello.rawValue)
        data.appendLE(sessionId)
        data.append(codecId)
        data.appendLE(maxWidth)
        data.append(fps)
        data.append(quality)
        data.appendLE(clientTsUs)
        return data
    }

    static func buildRequestIDR(sessionId: UInt32) -> Data {
        var data = Data(capacity: 5)
        data.append(RCPacketType.requestIDR.rawValue)
        data.appendLE(sessionId)
        return data
    }

    static func buildSwitchMonitor(sessionId: UInt32, monitor: UInt8) -> Data {
        var data = Data(capacity: 6)
        data.append(RCPacketType.switchMonitor.rawValue)
        data.appendLE(sessionId)
        data.append(monitor)
        return data
    }

    static func buildUDPBind(sessionId: UInt32) -> Data {
        var data = Data(capacity: 5)
        data.append(RCPacketType.udpBind.rawValue)
        data.appendLE(sessionId)
        return data
    }

    static func buildStreamOptions(sessionId: UInt32, transportPref: UInt8, fecPercent: UInt8, bitrateMbps: UInt8) -> Data {
        var data = Data(capacity: 8)
        data.append(RCPacketType.streamOptions.rawValue)
        data.appendLE(sessionId)
        data.append(transportPref)
        data.append(fecPercent)
        data.append(bitrateMbps)
        return data
    }

    static func buildClientStats(sessionId: UInt32, recvFpsX10: UInt16, fecRecovered: UInt16, dropped: UInt16, rttMs: UInt16) -> Data {
        var data = Data(capacity: 13)
        data.append(RCPacketType.clientStats.rawValue)
        data.appendLE(sessionId)
        data.appendLE(recvFpsX10)
        data.appendLE(fecRecovered)
        data.appendLE(dropped)
        data.appendLE(rttMs)
        return data
    }

    static func parseFECShard(_ data: Data) -> FECShardPacket? {
        guard data.count >= 27, data[0] == RCPacketType.fecShard.rawValue else { return nil }
        let flags = data[1]
        let frameId = data.readLE(UInt32.self, at: 2)
        let shardIdx = Int(data[6])
        let k = Int(data[7])
        let m = Int(data[8])
        let w = data.readLE(UInt16.self, at: 9)
        let h = data.readLE(UInt16.self, at: 11)
        let origLen = Int(data.readLE(UInt32.self, at: 13))
        let shardSz = Int(data.readLE(UInt16.self, at: 17))
        let ptsUs = data.readLE(UInt64.self, at: 19)
        guard shardSz > 0, data.count >= 27 + shardSz else { return nil }
        let payload = data.subdata(in: 27..<(27 + shardSz))
        return FECShardPacket(
            isKeyframe: (flags & 1) != 0,
            isHEVC: (flags & 2) != 0,
            frameId: frameId,
            shardIndex: shardIdx,
            dataShards: k,
            parityShards: m,
            width: w,
            height: h,
            originalLen: origLen,
            shardSize: shardSz,
            ptsUs: ptsUs,
            payload: payload
        )
    }

    static func buildMouseRel(sessionId: UInt32, dx: Float, dy: Float) -> Data {
        var data = Data(capacity: 13)
        data.append(RCPacketType.mouseRel.rawValue)
        data.appendLE(sessionId)
        data.appendLE(dx)
        data.appendLE(dy)
        return data
    }

    static func buildMouseAbs(sessionId: UInt32, monitor: UInt8 = 1, nx: Float, ny: Float) -> Data {
        var data = Data(capacity: 14)
        data.append(RCPacketType.mouseAbs.rawValue)
        data.appendLE(sessionId)
        data.append(monitor)
        data.appendLE(nx)
        data.appendLE(ny)
        return data
    }

    static func buildMouseButton(
        sessionId: UInt32,
        monitor: UInt8 = 1,
        button: MouseButton,
        action: MouseAction,
        nx: Float = -1,
        ny: Float = -1
    ) -> Data {
        var data = Data(capacity: 16)
        data.append(RCPacketType.mouseButton.rawValue)
        data.appendLE(sessionId)
        data.append(monitor)
        data.append(button.rawValue)
        data.append(action.rawValue)
        data.appendLE(nx)
        data.appendLE(ny)
        return data
    }

    static func buildMouseWheel(sessionId: UInt32, dx: Float, dy: Float) -> Data {
        var data = Data(capacity: 13)
        data.append(RCPacketType.mouseWheel.rawValue)
        data.appendLE(sessionId)
        data.appendLE(dx)
        data.appendLE(dy)
        return data
    }

    static func buildKey(sessionId: UInt32, action: KeyAction, vk: UInt16) -> Data {
        var data = Data(capacity: 8)
        data.append(RCPacketType.key.rawValue)
        data.appendLE(sessionId)
        data.append(action.rawValue)
        data.appendLE(vk)
        return data
    }

    static func buildHotkey(sessionId: UInt32, vks: [UInt16]) -> Data {
        var data = Data(capacity: 6 + vks.count * 2)
        data.append(RCPacketType.hotkey.rawValue)
        data.appendLE(sessionId)
        data.append(UInt8(min(255, vks.count)))
        for vk in vks.prefix(255) {
            data.appendLE(vk)
        }
        return data
    }

    static func buildUnicodeText(sessionId: UInt32, text: String) -> Data {
        let utf8 = Data(text.utf8.prefix(1200))
        var data = Data(capacity: 7 + utf8.count)
        data.append(RCPacketType.unicodeText.rawValue)
        data.appendLE(sessionId)
        data.appendLE(UInt16(utf8.count))
        data.append(utf8)
        return data
    }

    static func parseVideoConfig(_ data: Data) -> VideoConfigPacket? {
        guard data.count >= 7, data[0] == RCPacketType.videoConfig.rawValue else { return nil }
        let isHEVC = data[1] == 2
        let width = data.readLE(UInt16.self, at: 2)
        let height = data.readLE(UInt16.self, at: 4)
        let count = Int(data[6])
        var offset = 7
        var sets: [Data] = []
        sets.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 2 <= data.count else { return nil }
            let len = Int(data.readLE(UInt16.self, at: offset))
            offset += 2
            guard offset + len <= data.count else { return nil }
            sets.append(data.subdata(in: offset..<(offset + len)))
            offset += len
        }
        return VideoConfigPacket(isHEVC: isHEVC, width: width, height: height, parameterSets: sets)
    }

    static func parseVideoSlice(_ data: Data) -> VideoSliceHeader? {
        guard data.count > 22, data[0] == RCPacketType.videoSlice.rawValue else { return nil }
        let flags = data[1]
        let frameId = data.readLE(UInt32.self, at: 2)
        let chunkIdx = data.readLE(UInt16.self, at: 6)
        let chunkCnt = data.readLE(UInt16.self, at: 8)
        let width = data.readLE(UInt16.self, at: 10)
        let height = data.readLE(UInt16.self, at: 12)
        let ptsUs = data.readLE(UInt64.self, at: 14)
        let payload = data.subdata(in: 22..<data.count)
        return VideoSliceHeader(
            isKeyframe: (flags & 1) != 0,
            isHEVC: (flags & 2) != 0,
            frameId: frameId,
            chunkIndex: chunkIdx,
            chunkCount: chunkCnt,
            width: width,
            height: height,
            ptsUs: ptsUs,
            payload: payload
        )
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Float) {
        appendLE(value.bitPattern)
    }

    func readLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        _ = Swift.withUnsafeMutableBytes(of: &value) { dst in
            copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: value)
    }
}

/// Win32 Virtual Key codes for native keyboard & shortcut injection
enum WinVK {
    static let backspace: UInt16 = 0x08
    static let tab: UInt16       = 0x09
    static let enter: UInt16     = 0x0D
    static let shift: UInt16     = 0x10
    static let ctrl: UInt16      = 0x11
    static let alt: UInt16       = 0x12
    static let escape: UInt16    = 0x1B
    static let space: UInt16     = 0x20
    static let pageUp: UInt16    = 0x21
    static let pageDown: UInt16  = 0x22
    static let end: UInt16       = 0x23
    static let home: UInt16      = 0x24
    static let left: UInt16      = 0x25
    static let up: UInt16        = 0x26
    static let right: UInt16     = 0x27
    static let down: UInt16      = 0x28
    static let delete: UInt16    = 0x2E
    static let lWin: UInt16      = 0x5B
    static let f1: UInt16        = 0x70
    static let f4: UInt16        = 0x73
    static let f5: UInt16        = 0x74
    static let f11: UInt16       = 0x7A

    static func fromASCII(_ ch: Character) -> UInt16? {
        guard let ascii = ch.uppercased().first?.asciiValue else { return nil }
        if (ascii >= 0x41 && ascii <= 0x5A) || (ascii >= 0x30 && ascii <= 0x39) {
            return UInt16(ascii)
        }
        switch ch {
        case " ": return space
        case "-": return 0xBD
        case "=": return 0xBB
        case "[": return 0xDB
        case "]": return 0xDD
        case "\\": return 0xDC
        case ";": return 0xBA
        case "'": return 0xDE
        case ",": return 0xBC
        case ".": return 0xBE
        case "/": return 0xBF
        case "`": return 0xC0
        default: return nil
        }
    }

    static func fromHIDUsage(_ usage: UIKeyboardHIDUsage) -> UInt16? {
        let raw = usage.rawValue
        // A..Z (0x04..0x1D) -> 0x41..0x5A
        if raw >= 0x04 && raw <= 0x1D { return UInt16(0x41 + (raw - 0x04)) }
        // 1..9 (0x1E..0x26) -> 0x31..0x39
        if raw >= 0x1E && raw <= 0x26 { return UInt16(0x31 + (raw - 0x1E)) }
        if raw == 0x27 { return 0x30 } // 0
        // F1..F12 (0x3A..0x45) -> 0x70..0x7B
        if raw >= 0x3A && raw <= 0x45 { return UInt16(0x70 + (raw - 0x3A)) }

        switch usage {
        case .keyboardReturnOrEnter: return enter
        case .keyboardEscape: return escape
        case .keyboardDeleteOrBackspace: return backspace
        case .keyboardTab: return tab
        case .keyboardSpacebar: return space
        case .keyboardDeleteForward: return delete
        case .keyboardRightArrow: return right
        case .keyboardLeftArrow: return left
        case .keyboardDownArrow: return down
        case .keyboardUpArrow: return up
        case .keyboardHome: return home
        case .keyboardEnd: return end
        case .keyboardPageUp: return pageUp
        case .keyboardPageDown: return pageDown
        case .keyboardLeftControl, .keyboardRightControl: return ctrl
        case .keyboardLeftShift, .keyboardRightShift: return shift
        case .keyboardLeftAlt, .keyboardRightAlt: return alt
        case .keyboardLeftGUI, .keyboardRightGUI: return lWin
        case .keyboardHyphen: return 0xBD
        case .keyboardEqualSign: return 0xBB
        case .keyboardOpenBracket: return 0xDB
        case .keyboardCloseBracket: return 0xDD
        case .keyboardBackslash: return 0xDC
        case .keyboardSemicolon: return 0xBA
        case .keyboardQuote: return 0xDE
        case .keyboardComma: return 0xBC
        case .keyboardPeriod: return 0xBE
        case .keyboardSlash: return 0xBF
        case .keyboardGraveAccentAndTilde: return 0xC0
        default: return nil
        }
    }
}
