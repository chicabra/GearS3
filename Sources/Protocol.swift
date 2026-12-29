import Foundation

/// Wire format shared with the watch service (proto.h).
/// Every packet: [type][flags][payload]. flags bit0 = last fragment, bit1 = final transcript.
enum Wire {
    static let watchService = "7B1E0010-6F5A-4C2B-9D3E-53A3C0DE0001"
    static let bridgeService = "7B1E0001-6F5A-4C2B-9D3E-53A3C0DE0001"
    static let rx = "7B1E0002-6F5A-4C2B-9D3E-53A3C0DE0001"
    static let tx = "7B1E0003-6F5A-4C2B-9D3E-53A3C0DE0001"
    static let sampleRate = 16_000

    enum FromWatch: UInt8 { case select = 0x01, recStart, audio, recEnd, send, discard, quiet, ping, speak }
    enum ToWatch: UInt8 { case status = 0x81, transcript, answer, voiceStart, voice, voiceEnd, error = 0x8F, trace = 0x90 }

    static func packet(_ type: ToWatch, flags: UInt8 = 1, _ payload: Data = Data()) -> Data {
        Data([type.rawValue, flags]) + payload
    }

    static func text(_ type: ToWatch, _ string: String, isFinal: Bool = false, mtu: Int) -> [Data] {
        let bytes = [UInt8](string.utf8)
        let size = max(1, mtu - 2)
        let finalFlag: UInt8 = isFinal ? 2 : 0
        if bytes.isEmpty { return [packet(type, flags: 1 | finalFlag)] }
        return stride(from: 0, to: bytes.count, by: size).map { start in
            let end = min(start + size, bytes.count)
            return packet(type, flags: finalFlag | (end == bytes.count ? 1 : 0), Data(bytes[start..<end]))
        }
    }
}

/// IMA ADPCM, 4 bits per sample. Each block starts with its own state, so blocks decode independently.
struct ADPCM {
    private static let steps: [Int] = [7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767]
    private static let indexShift: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]
    private var predictor = 0
    private var index = 0

    init() {}

    private mutating func apply(_ nibble: Int) -> Int16 {
        let step = ADPCM.steps[index]
        var diff = step >> 3
        if nibble & 4 != 0 { diff += step }
        if nibble & 2 != 0 { diff += step >> 1 }
        if nibble & 1 != 0 { diff += step >> 2 }
        predictor = min(32767, max(-32768, predictor + (nibble & 8 != 0 ? -diff : diff)))
        index = min(88, max(0, index + ADPCM.indexShift[nibble & 7]))
        return Int16(predictor)
    }

    private mutating func nibble(for sample: Int16) -> Int {
        let step = ADPCM.steps[index]
        var diff = Int(sample) - predictor
        var n = 0
        if diff < 0 { n = 8; diff = -diff }
        if diff >= step { n |= 4; diff -= step }
        if diff >= step >> 1 { n |= 2; diff -= step >> 1 }
        if diff >= step >> 2 { n |= 1 }
        _ = apply(n)
        return n
    }

    mutating func encode(_ pcm: ArraySlice<Int16>) -> Data {
        let state = UInt16(bitPattern: Int16(predictor))
        var out = Data([UInt8(state & 255), UInt8(state >> 8), UInt8(index)])
        var i = pcm.startIndex
        while i < pcm.endIndex {
            let a = nibble(for: pcm[i])
            let b = i + 1 < pcm.endIndex ? nibble(for: pcm[i + 1]) : 0
            out.append(UInt8(a | (b << 4)))
            i += 2
        }
        return out
    }

    static func decode(_ data: Data) -> [Int16] {
        let bytes = [UInt8](data)
        guard bytes.count > 3, bytes[2] <= 88 else { return [] }
        var s = ADPCM()
        s.predictor = Int(Int16(bitPattern: UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)))
        s.index = Int(bytes[2])
        var out: [Int16] = []
        out.reserveCapacity((bytes.count - 3) * 2)
        for byte in bytes[3...] {
            out.append(s.apply(Int(byte & 15)))
            out.append(s.apply(Int(byte >> 4)))
        }
        return out
    }
}
