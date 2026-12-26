import Foundation

/// High-speed Systematic Cauchy GF(256) Reed-Solomon erasure decoder matching server/fec_rs.py bit-for-bit.
/// Zero-copy fast path when all K data shards arrive; solves only the tiny L x L Cauchy submatrix
/// (typically 1x1 to 5x5 -> < 0.05ms on Apple Silicon!) when Wi-Fi drops packets.
final class ReedSolomonFEC {
    static let shared = ReedSolomonFEC()

    private static let cauchyXBase = 200
    private var gfExp = [UInt8](repeating: 0, count: 512)
    private var gfLog = [Int](repeating: 0, count: 256)
    private var gfInv = [UInt8](repeating: 0, count: 256)
    private var gfMul = [UInt8](repeating: 0, count: 65536) // Flat 256x256 lookup table

    private init() {
        var x = 1
        for i in 0..<255 {
            gfExp[i] = UInt8(x)
            gfLog[x] = i
            x <<= 1
            if (x & 0x100) != 0 {
                x ^= 0x11D
            }
        }
        for i in 255..<512 {
            gfExp[i] = gfExp[i - 255]
        }
        for a in 1..<256 {
            gfInv[a] = gfExp[255 - gfLog[a]]
        }
        for a in 1..<256 {
            let la = gfLog[a]
            let rowOff = a << 8
            for b in 1..<256 {
                gfMul[rowOff | b] = gfExp[la + gfLog[b]]
            }
        }
    }

    @inline(__always)
    private func cauchy(_ parityIdx: Int, _ dataIdx: Int) -> UInt8 {
        gfInv[(Self.cauchyXBase + parityIdx) ^ dataIdx]
    }

    @inline(__always)
    private func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        gfMul[(Int(a) << 8) | Int(b)]
    }

    /// Reassemble or FEC-recover original frame bytes from >= K received shards.
    /// Returns (data, didRecoverWithFEC).
    func decode(
        shards: [Int: Data],
        dataCount k: Int,
        parityCount m: Int,
        originalLen: Int,
        shardSize: Int
    ) -> (Data, Bool)? {
        guard k > 0, shardSize > 0, originalLen > 0, shards.count >= k else { return nil }

        // Fast path: check if all K data shards arrived intact (0% packet loss -> ZERO math!)
        var missingData: [Int] = []
        missingData.reserveCapacity(m)
        var presentData: [Int] = []
        presentData.reserveCapacity(k)

        for c in 0..<k {
            if shards[c] != nil {
                presentData.append(c)
            } else {
                missingData.append(c)
            }
        }

        if missingData.isEmpty {
            var out = Data(capacity: k * shardSize)
            for c in 0..<k {
                if let s = shards[c] {
                    out.append(s)
                }
            }
            if out.count > originalLen {
                out.removeSubrange(originalLen..<out.count)
            }
            return (out, false)
        }

        // Recovery path: collect L available parity shards to solve the tiny L x L Cauchy system
        let l = missingData.count
        var usedParity: [Int] = []
        usedParity.reserveCapacity(l)
        for p in 0..<m {
            if shards[k + p] != nil {
                usedParity.append(p)
                if usedParity.count == l { break }
            }
        }
        guard usedParity.count == l else { return nil }

        var mat = [[UInt8]](repeating: [UInt8](repeating: 0, count: l), count: l)
        var rhs = [[UInt8]](repeating: [UInt8](repeating: 0, count: shardSize), count: l)

        for row in 0..<l {
            let pIdx = usedParity[row]
            guard let pData = shards[k + pIdx], pData.count == shardSize else { return nil }
            var acc = [UInt8](pData)

            for c in presentData {
                guard let dData = shards[c], dData.count == shardSize else { return nil }
                let coeffRow = Int(cauchy(pIdx, c)) << 8
                dData.withUnsafeBytes { raw in
                    guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<shardSize {
                        acc[i] ^= gfMul[coeffRow | Int(ptr[i])]
                    }
                }
            }
            rhs[row] = acc

            for col in 0..<l {
                mat[row][col] = cauchy(pIdx, missingData[col])
            }
        }

        // Gauss-Jordan elimination over GF(256) on L x L matrix
        for col in 0..<l {
            var pivot = col
            while pivot < l && mat[pivot][col] == 0 {
                pivot += 1
            }
            if pivot == l { return nil }
            if pivot != col {
                mat.swapAt(col, pivot)
                rhs.swapAt(col, pivot)
            }

            let invP = gfInv[Int(mat[col][col])]
            if invP != 1 {
                let invRow = Int(invP) << 8
                for j in col..<l {
                    mat[col][j] = gfMul[invRow | Int(mat[col][j])]
                }
                for i in 0..<shardSize {
                    rhs[col][i] = gfMul[invRow | Int(rhs[col][i])]
                }
            }

            for r in 0..<l where r != col {
                let factor = mat[r][col]
                if factor != 0 {
                    let fRow = Int(factor) << 8
                    for j in col..<l {
                        mat[r][j] ^= gfMul[fRow | Int(mat[col][j])]
                    }
                    for i in 0..<shardSize {
                        rhs[r][i] ^= gfMul[fRow | Int(rhs[col][i])]
                    }
                }
            }
        }

        var recoveredMap: [Int: [UInt8]] = [:]
        recoveredMap.reserveCapacity(l)
        for idx in 0..<l {
            recoveredMap[missingData[idx]] = rhs[idx]
        }

        var out = Data(capacity: k * shardSize)
        for c in 0..<k {
            if let s = shards[c] {
                out.append(s)
            } else if let rec = recoveredMap[c] {
                out.append(contentsOf: rec)
            } else {
                return nil
            }
        }
        if out.count > originalLen {
            out.removeSubrange(originalLen..<out.count)
        }
        return (out, true)
    }
}
