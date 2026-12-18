import Foundation

/// MLEC layout 11 with dmp2 pixel records: the body Xcode 27.2's actool
/// writes for image set bitmaps (app icons keep `MLECBody`'s layout 4).
/// On by default; `ASSETKIT_DMP2=0` gives every bitmap `MLECBody` again.
///
/// Layout verified against Xcode Cloud cars (two apps, 117 renditions):
///
///   MLEC magic, flags u32 (bit 1 opaque, bit 0 set when the body is KCBC
///   chunks), layout u32 11, then
///   - one record: u32 16 + record length, the record wrapper, the record;
///   - chunks (more than `chunkPixels` pixels): u32 chunk count, then per
///     chunk KCBC, 8 zero bytes, u32 rows, u32 16 + record length, the
///     record wrapper, the record. A chunk holds floor(chunkPixels / width)
///     rows (1536x1024: 682 + 342; 750x1530: 1398 + 132).
///   Record wrapper: u32 1, u32 components (4 BGRA, 2 GA8), u32 record
///   length, u32 0.
///
/// dmp2 record: "dmp2", mode u8, 1, 10, components u8, u16 width, u16 first
/// band rows, u32 first stream length, the first LZFSE stream, then u32
/// length + stream for each further band. A band holds floor(bandPixels /
/// width) rows (600 wide: 498, 1000 wide: 299).
///
/// Mode 3: the band's premultiplied BGRA bytes. Mode 2: the alpha plane, one
/// predictor id per row, then the high bytes and the low bytes of the
/// residuals (z = 2|r| + (r < 0)) of Y, Co, Cg (gray alone for GA8), zero
/// padded to a multiple of 16. Co = (B - R) / 2, t = R + Co, Cg = (G - t) / 2,
/// Y = t + Cg, divisions toward zero, so colors may come back 1 off; alpha is
/// exact. Each row takes the predictor with the least sum of log2(1 + |r|):
/// 0 none, 1 left or up (picked by Y), 2 left, 3 up, 4 mean of left and up;
/// a band's first row only 0 or 2.
/// Each record takes the smaller of modes 2 and 3 (GA8: mode 2 only).
enum DMP2Body {
    static let chunkPixels = 1_048_576
    static let bandPixels = 299_008

    static var enabled: Bool {
        ProcessInfo.processInfo.environment["ASSETKIT_DMP2"] != "0"
    }

    static func encode(
        width: UInt32,
        height: UInt32,
        gray: Bool,
        opaque: Bool,
        pixels: [UInt8],
        chunkPixels: Int = chunkPixels,
        bandPixels: Int = bandPixels
    ) -> Data {
        let w = Int(width), h = Int(height)
        let components = UInt32(gray ? 2 : 4)
        let chunkRows = max(1, chunkPixels / w)
        var out = ByteWriter()
        out.writeFourCC("MLEC")
        if h <= chunkRows {
            let rec = record(width: w, rows: 0..<h, gray: gray, pixels: pixels, bandPixels: bandPixels)
            out.writeLE(UInt32(opaque ? 2 : 0))
            out.writeLE(UInt32(11))
            out.writeLE(UInt32(16 + rec.count))
            writeWrapper(&out, components: components, length: rec.count)
            out.write(rec)
        } else {
            out.writeLE(UInt32(opaque ? 3 : 1))
            out.writeLE(UInt32(11))
            out.writeLE(UInt32((h + chunkRows - 1) / chunkRows))
            for start in stride(from: 0, to: h, by: chunkRows) {
                let rows = start..<min(h, start + chunkRows)
                let rec = record(width: w, rows: rows, gray: gray, pixels: pixels, bandPixels: bandPixels)
                out.writeFourCC("KCBC")
                out.writeZeros(8)
                out.writeLE(UInt32(rows.count))
                out.writeLE(UInt32(16 + rec.count))
                writeWrapper(&out, components: components, length: rec.count)
                out.write(rec)
            }
        }
        return out.data
    }

    private static func writeWrapper(_ out: inout ByteWriter, components: UInt32, length: Int) {
        out.writeLE(UInt32(1))
        out.writeLE(components)
        out.writeLE(UInt32(length))
        out.writeLE(UInt32(0))
    }

    /// One dmp2 record for `rows` of the image; `mode` nil picks the smaller.
    static func record(
        width w: Int,
        rows: Range<Int>,
        gray: Bool,
        pixels: [UInt8],
        bandPixels: Int = bandPixels,
        mode: UInt8? = nil
    ) -> [UInt8] {
        let bpp = gray ? 2 : 4
        // The record's band height field is a u16 (only images under 5 pixels wide reach it).
        let bandRows = min(0xFFFF, max(1, bandPixels / w))
        var bands: [Range<Int>] = []
        for start in stride(from: rows.lowerBound, to: rows.upperBound, by: bandRows) {
            bands.append(start..<min(rows.upperBound, start + bandRows))
        }
        func streams(_ m: UInt8) -> [[UInt8]] {
            bands.map { band in
                let slice = Array(pixels[band.lowerBound * w * bpp..<band.upperBound * w * bpp])
                return LZFSE.encode(m == 2 ? mode2Raw(width: w, rows: band.count, gray: gray, pixels: slice) : slice)
            }
        }
        let chosen: UInt8
        let data: [[UInt8]]
        if let mode {
            chosen = mode
            data = streams(mode)
        } else if gray {
            chosen = 2
            data = streams(2)
        } else {
            let two = streams(2), three = streams(3)
            let size2 = two.reduce(0) { $0 + $1.count }, size3 = three.reduce(0) { $0 + $1.count }
            (chosen, data) = size2 < size3 ? (2, two) : (3, three)
        }
        var out = ByteWriter()
        out.writeFourCC("dmp2")
        out.write([chosen, 1, 10, UInt8(bpp)])
        out.writeLE(UInt16(w))
        out.writeLE(UInt16(bands[0].count))
        for stream in data {
            out.writeLE(UInt32(stream.count))
            out.write(stream)
        }
        return [UInt8](out.data)
    }

    /// log2(1 + k), the row cost of a residual of magnitude k.
    private static let cost: [Double] = (0..<2048).map { log2(1 + Double($0)) }

    /// Uncompressed mode 2 band: alpha, predictors, high bytes, low bytes, padding.
    static func mode2Raw(width w: Int, rows h: Int, gray: Bool, pixels p: [UInt8]) -> [UInt8] {
        let c = gray ? 1 : 3, bpp = gray ? 2 : 4, n = w * h
        var domain = [Int32](repeating: 0, count: n * c)
        var alpha = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let o = i * bpp
            if gray {
                domain[i] = Int32(p[o])
                alpha[i] = p[o + 1]
            } else {
                let b = Int32(p[o]), g = Int32(p[o + 1]), r = Int32(p[o + 2])
                let co = (b - r) / 2, t = r + co, cg = (g - t) / 2
                domain[i * 3] = t + cg
                domain[i * 3 + 1] = co
                domain[i * 3 + 2] = cg
                alpha[i] = p[o + 3]
            }
        }
        var predictors = [UInt8](repeating: 0, count: h)
        var codes = [UInt16](repeating: 0, count: n * c)
        var rowResiduals = [[Int32]](repeating: [Int32](repeating: 0, count: w * c), count: 5)
        for y in 0..<h {
            let row = y * w * c, up = row - w * c
            func value(_ x: Int, _ k: Int) -> Int32 { domain[row + x * c + k] }
            func above(_ x: Int, _ k: Int) -> Int32 { y > 0 ? domain[up + x * c + k] : 0 }
            var best = 0
            var bestCost = Double.infinity
            // A band's first row takes predictor 0 or 2 only, as actool writes it: Apple's
            // reader leaves the whole image empty for 1 there (1 and 2 tie on that row).
            for pred in y == 0 ? [0, 2] : [0, 1, 2, 3, 4] {
                var total = 0.0
                for x in 0..<w {
                    // Predictor 1 picks left or up once for the whole pixel, from channel 0.
                    let useLeft = x > 0 && abs(above(x, 0) - above(x - 1, 0)) <= abs(value(x - 1, 0) - above(x - 1, 0))
                    for k in 0..<c {
                        let left: Int32 = x > 0 ? value(x - 1, k) : 0
                        let upper = above(x, k)
                        let base: Int32
                        switch pred {
                        case 0: base = 0
                        case 1: base = x == 0 ? upper : (useLeft ? left : upper)
                        case 2: base = left
                        case 3: base = upper
                        default: base = x == 0 ? upper : (left + upper + 1) / 2
                        }
                        let r = value(x, k) - base
                        rowResiduals[pred][x * c + k] = r
                        total += cost[min(Int(abs(r)), cost.count - 1)]
                    }
                }
                if total < bestCost {
                    bestCost = total
                    best = pred
                }
            }
            predictors[y] = UInt8(best)
            for (i, r) in rowResiduals[best].enumerated() {
                codes[row + i] = UInt16(2 * abs(r) + (r < 0 ? 1 : 0))
            }
        }
        var raw = alpha
        raw.reserveCapacity(n + h + 2 * n * c + 15)
        raw += predictors
        raw += codes.map { UInt8($0 >> 8) }
        raw += codes.map { UInt8($0 & 0xFF) }
        raw += [UInt8](repeating: 0, count: (16 - raw.count % 16) % 16)
        return raw
    }
}
