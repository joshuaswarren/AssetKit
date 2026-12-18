import CLZFSE
import Foundation
import Testing
@testable import AssetKit

/// The dmp2 body (MLEC layout 11) decodes back to its pixels: chunks, bands,
/// modes 2 and 3, BGRA and GA8. Mode 2 may move each color by 1 (YCoCg with
/// divisions toward zero, as actool); alpha is exact.
@Suite("DMP2Body")
struct DMP2BodyTests {
    @Test("chunks, bands and both modes decode to the source pixels")
    func roundTrip() throws {
        let w = 9, h = 7
        var state: UInt32 = 12345
        func next() -> UInt8 {
            state = state &* 1_103_515_245 &+ 12345
            return UInt8(truncatingIfNeeded: state >> 16)
        }
        // Smooth left half (predictors win, mode 2), noisy right half.
        var bgra = [UInt8](), gray = [UInt8]()
        for y in 0..<h {
            for x in 0..<w {
                let a: UInt8 = x == 0 ? 0 : (y == 3 ? 128 : 255)
                let base = x < 5 ? [UInt8(x * 20 + y), UInt8(y * 30), UInt8(200 - x * 10)] : [next(), next(), next()]
                bgra += base.map { UInt8((Int($0) * Int(a) + 127) / 255) } + [a]
                gray += [UInt8((Int(base[0]) * Int(a) + 127) / 255), a]
            }
        }
        for (pixels, isGray) in [(bgra, false), (gray, true)] {
            // 2 chunks of 4 + 3 rows, bands of 2 rows.
            let body = [UInt8](DMP2Body.encode(width: UInt32(w), height: UInt32(h), gray: isGray, opaque: false,
                                              pixels: pixels, chunkPixels: 36, bandPixels: 18))
            #expect(Array(body[0..<4]) == Array("MLEC".utf8))
            #expect(u32(body, 4) == 1 && u32(body, 8) == 11 && u32(body, 12) == 2)
            var decoded = [UInt8](), pos = 16
            for _ in 0..<2 {
                #expect(Array(body[pos..<pos + 4]) == Array("KCBC".utf8))
                let size = Int(u32(body, pos + 16))
                #expect(u32(body, pos + 28) + 16 == UInt32(size))
                decoded += try decodeRecord(Array(body[pos + 36..<pos + 20 + size]))
                pos += 20 + size
            }
            #expect(pos == body.count && decoded.count == pixels.count)
            for i in 0..<pixels.count {
                let isAlpha = isGray ? i % 2 == 1 : i % 4 == 3
                #expect(abs(Int(decoded[i]) - Int(pixels[i])) <= (isAlpha ? 0 : 1))
            }
            for mode: UInt8 in isGray ? [2] : [2, 3] {
                let rec = DMP2Body.record(width: w, rows: 0..<h, gray: isGray, pixels: pixels, bandPixels: 27, mode: mode)
                let back = try decodeRecord(rec)
                #expect(rec[4] == mode && back.count == pixels.count)
                #expect(zip(back, pixels).allSatisfy { abs(Int($0) - Int($1)) <= (mode == 3 ? 0 : 1) })
            }
        }
    }

    @Test("Zero-height bitmap falls back cleanly without crashing dmp2")
    func zeroHeightFallsBack() {
        let body = BitmapBody(
            width: 20, height: 0, pixelsBGRA: [], colorSpaceID: 1, kind: .image, renditionName: "Empty.png"
        )
        let csi = CSIWriter.bitmap(name: "Empty", body: body, scaleFactor: 1)
        #expect(csi.count >= 184)
    }

    private func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    private func inflate(_ stream: ArraySlice<UInt8>) -> [UInt8] {
        let input = Array(stream)
        var out = [UInt8](repeating: 0, count: 1 << 20)
        let n = input.withUnsafeBufferPointer { i in
            out.withUnsafeMutableBufferPointer { lzfse_decode_buffer($0.baseAddress!, $0.count, i.baseAddress!, i.count, nil) }
        }
        return Array(out.prefix(n))
    }

    /// The reader side of the format, after the Xcode-written records it was taken from.
    private func decodeRecord(_ rec: [UInt8]) throws -> [UInt8] {
        let mode = rec[4], bpp = Int(rec[7]), w = Int(rec[8]) | Int(rec[9]) << 8
        let c = bpp == 2 ? 1 : 3
        var pixels = [UInt8](), pos = 12
        while pos < rec.count {
            let len = Int(u32(rec, pos))
            let raw = inflate(rec[pos + 4..<pos + 4 + len])
            pos += 4 + len
            if mode == 3 {
                pixels += raw
                continue
            }
            // n + rows + 2nc bytes, padded to 16: w(1 + 2c) + 1 bytes per row.
            let rows = raw.count / (w * (1 + 2 * c) + 1)
            let n = w * rows
            // Apple's reader rejects a band whose first row uses another predictor.
            #expect([0, 2].contains(raw[n]))
            var dom = [Int32](repeating: 0, count: n * c)
            for y in 0..<rows {
                let pred = raw[n + y]
                for x in 0..<w {
                    let useLeft: Bool = {
                        guard x > 0 else { return false }
                        let up = y > 0 ? dom[((y - 1) * w + x) * c] : 0
                        let ul = y > 0 ? dom[((y - 1) * w + x - 1) * c] : 0
                        return abs(up - ul) <= abs(dom[(y * w + x - 1) * c] - ul)
                    }()
                    for k in 0..<c {
                        let i = (y * w + x) * c + k
                        let z = Int32(raw[n + rows + i]) << 8 | Int32(raw[n + rows + n * c + i])
                        let r = z & 1 == 1 ? -(z >> 1) : z >> 1
                        let left: Int32 = x > 0 ? dom[i - c] : 0
                        let up: Int32 = y > 0 ? dom[i - w * c] : 0
                        let base: Int32
                        switch pred {
                        case 0: base = 0
                        case 1: base = x == 0 ? up : (useLeft ? left : up)
                        case 2: base = left
                        case 3: base = up
                        default: base = x == 0 ? up : (left + up + 1) / 2
                        }
                        dom[i] = base + r
                    }
                }
            }
            for i in 0..<n {
                let a = raw[i]
                if c == 1 {
                    pixels += [UInt8(dom[i]), a]
                } else {
                    let yv = dom[i * 3], co = dom[i * 3 + 1], cg = dom[i * 3 + 2], t = yv - cg
                    pixels += [t + co, yv + cg, t - co].map { UInt8(max(0, min(255, $0))) } + [a]
                }
            }
        }
        return pixels
    }
}
