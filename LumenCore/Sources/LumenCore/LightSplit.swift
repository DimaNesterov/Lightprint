import Foundation

/// How a marked source itself looked during one moment's scan.
public struct SourceMeasurement: Equatable, Sendable {
    /// Brightness, same units as surface radiance: the median of a window's samples (a lamp mirrored in the
    /// glass does not count), the 90th percentile of a lamp's.
    public var level: Float
    /// Mean linear RGB of the unsaturated samples (the source's colour); nil if none were seen.
    public var color: Vec3?
    /// Share of the samples that were saturated: the level of a clipped source is only a lower bound.
    public var clipped: Float

    public init(level: Float, color: Vec3? = nil, clipped: Float = 0) {
        self.level = level
        self.color = color
        self.clipped = clipped
    }
}

/// Who lit what: splits each lit surface cell's direct light between the shining sources, by physics fitted to
/// the moment's measured light (prototype: `prototype/split.py`).
///
/// 1. Geometry. For every cell, the light each source could give it per unit power, with a line of sight
///    through the scanned surfaces (a blocked line still counts 10%: LiDAR has holes and noise):
///    - window: its measured radiance × its form factor (4×4 patches, |cos| at the surface, cos at the glass,
///      / π r²). A diffuse window can light a surface at most as brightly as albedo × this.
///    - sun: |cos| where a parallel beam through the window lands. The beam is found from the bright patch
///      shaped like the window, with a sharp edge.
///    - lamp: |cos| / r².
/// 2. Power. One robust fit in log space (albedo varies from cell to cell): luminance ≈ Σ aₖ Gₖ + ambient.
///    A window's aₖ is an albedo, at most 0.9, unless the window itself was clipped; sun, lamps and ambient are
///    free. The fit starts from every source alone, all together and a linear fit, and keeps the best.
/// 3. Shares. A lit cell's direct light goes to each source in proportion to aₖ Gₖ there.
///
/// Colour does not decide who lit what (a beige wall would pass for lamp light); it only colours the rays: a
/// source's light at a cell has the cell's measured colour where the source dominates, and the source's own
/// colour where it is a minor contributor.
enum LightSplit {
    struct Result {
        /// Share of lit cell i's direct light given by source s: `shares[i * sourceCount + s]`.
        var shares: [Float]
        /// Linear RGB of source s's light at lit cell i, same layout (only its chromaticity matters).
        var colors: [Vec3]
    }

    static let maxAlbedo: Float = 0.9
    static let blockedLight: Float = 0.1
    static let surfaceOffset: Float = 0.10
    static let marchStep: Float = 0.03
    /// A sun beam must lower the fit's objective by at least this share to be believed.
    static let sunGain: Double = 0.1

    /// - Parameters:
    ///   - luminance: luminance of every cell (any scale, the same as the sources' levels).
    ///   - lit: indices of the lit cells to split.
    static func split(positions: [Vec3], radiance: [Vec3], luminance: [Float], lit: [Int],
                      sources: [LightSource], shining: [Bool], measurements: [SourceMeasurement]) -> Result {
        let sourceCount = sources.count
        var shares = [Float](repeating: 0, count: lit.count * sourceCount)
        var colors = [Vec3](repeating: .zero, count: lit.count * sourceCount)
        for (i, v) in lit.enumerated() {
            for s in 0..<sourceCount { colors[i * sourceCount + s] = radiance[v] }
        }
        let on = (0..<sourceCount).filter { shining[$0] }
        guard !on.isEmpty, !lit.isEmpty else { return Result(shares: shares, colors: colors) }
        if on.count == 1 {
            for i in lit.indices { shares[i * sourceCount + on[0]] = 1 }
            return Result(shares: shares, colors: colors)
        }

        // The room's own cells (not the sources themselves).
        var room: [Int] = []
        room.reserveCapacity(positions.count)
        for v in positions.indices where luminance[v] > 0 && !sources.contains(where: { $0.contains(positions[v]) }) {
            room.append(v)
        }
        guard room.count >= 50 else { return Result(shares: shares, colors: colors) }
        let median = RoomRegistration.percentile(room.map { luminance[$0] }, 0.5)
        let fitCells = RoomRegistration.thin(room, to: 4000)
        let sunCells = RoomRegistration.thin(room, to: 6000)

        // Cells that need geometry: the fit's and the lit ones.
        var slot = [Int32](repeating: -1, count: positions.count)
        var cells: [Int] = []
        for v in fitCells + lit where slot[v] < 0 {
            slot[v] = Int32(cells.count)
            cells.append(v)
        }
        let hash = SpatialHash(points: positions, cell: 0.1)
        let normals = cells.map { RoomRegistration.normal(at: positions[$0], points: positions, hash: hash) }
        let occupancy = Occupancy(points: positions)
        var lo = Vec3(repeating: .greatestFiniteMagnitude), hi = Vec3(repeating: -.greatestFiniteMagnitude)
        for p in positions {
            lo = pointwiseMin(lo, p)
            hi = pointwiseMax(hi, p)
        }
        let centre = (lo + hi) * 0.5

        // One column of geometry per light component; `owner` is the source it belongs to.
        var columns: [[Float]] = []
        var owner: [Int] = []
        var upper: [Double] = []
        var isSun: [Bool] = []
        var sunNormals: [Vec3]?
        for s in on {
            let source = sources[s]
            switch source.kind {
            case .lamp:
                let t = source.points[0]
                columns.append(cells.indices.map { lampGeometry(t, positions[cells[$0]], normals[$0], occupancy) })
                owner.append(s)
                upper.append(.infinity)
                isSun.append(false)
            case .window:
                guard let w = source.windowPlane else { continue }
                let inward = (centre - w.center).dot(w.normal) > 0 ? w.normal : -w.normal
                let level = measurements[s].level
                columns.append(cells.indices.map {
                    windowGeometry(w, level: level, positions[cells[$0]], normals[$0], occupancy)
                })
                owner.append(s)
                upper.append(measurements[s].clipped < 0.5 ? Double(maxAlbedo) : .infinity)
                isSun.append(false)
                if sunNormals == nil {
                    sunNormals = sunCells.map { RoomRegistration.normal(at: positions[$0], points: positions, hash: hash) }
                }
                if let d = findSun(w, inward: inward, points: sunCells.map { positions[$0] }, normals: sunNormals ?? [],
                                   luminance: sunCells.map { luminance[$0] }, median: median) {
                    columns.append(cells.indices.map {
                        sunGeometry(w, direction: d, inward: inward, positions[cells[$0]], normals[$0], occupancy)
                    })
                    owner.append(s)
                    upper.append(.infinity)
                    isSun.append(true)
                }
            }
        }
        guard Set(owner).count >= 2 else {
            if let only = owner.first {
                for i in lit.indices { shares[i * sourceCount + only] = 1 }
            }
            return Result(shares: shares, colors: colors)
        }

        // Fit the components' powers to the measured light. A sun beam is kept only if it explains the light
        // clearly better than the room without it: a lamp's glow beside a window can look like a sun patch.
        let fitSlots = fitCells.map { Int(slot[$0]) }
        let y = fitCells.map { Double(luminance[$0]) }
        func fit(_ use: [Int]) -> (theta: [Double], objective: Double) {
            var g: [[Double]] = use.map { k in fitSlots.map { Double(columns[k][$0]) } }
            g.append([Double](repeating: 1, count: fitSlots.count))     // ambient
            let theta = fitPowers(y: y, g: g, upper: use.map { upper[$0] } + [.infinity])
            return (theta, objective(logY: y.map { log(max($0, 1e-30)) }, g: g, theta: theta, sigma: 0.4))
        }
        var use = Array(columns.indices)
        var result = fit(use)
        if isSun.contains(true) {
            let without = columns.indices.filter { !isSun[$0] }
            let plain = fit(without)
            if plain.objective - result.objective < sunGain * plain.objective {
                use = without
                result = plain
            }
        }
        var theta = [Double](repeating: 0, count: columns.count)
        for (j, k) in use.enumerated() { theta[k] = result.theta[j] }

        // Shares of the lit cells.
        for (i, v) in lit.enumerated() {
            let c = Int(slot[v])
            var total: Float = 0
            var direct = [Float](repeating: 0, count: sourceCount)
            for (k, s) in owner.enumerated() {
                let e = Float(theta[k]) * columns[k][c]
                direct[s] += e
                total += e
            }
            guard total > 0 else { continue }
            for s in on { shares[i * sourceCount + s] = direct[s] / total }
        }

        // Ray colours: the cell's colour where the source dominates, the source's own colour where it is minor.
        for s in on {
            var own: Vec3?
            let m = measurements[s]
            if let c = m.color, m.clipped < 0.5, Colorimetry.luminance(c) > 0 {
                own = unit(c)
            } else {
                var acc = Vec3.zero
                for (i, v) in lit.enumerated() where shares[i * sourceCount + s] >= 0.8 {
                    acc += unit(radiance[v]) * luminance[v]
                }
                if Colorimetry.luminance(acc) > 0 { own = unit(acc) }
            }
            guard let own else { continue }
            for (i, v) in lit.enumerated() {
                let f = shares[i * sourceCount + s]
                colors[i * sourceCount + s] = unit(radiance[v]) * f + own * (1 - f)
            }
        }
        return Result(shares: shares, colors: colors)
    }

    static func unit(_ rgb: Vec3) -> Vec3 {
        rgb / max(Colorimetry.luminance(rgb), 1e-12)
    }

    // MARK: Geometry

    static func lampGeometry(_ t: Vec3, _ p: Vec3, _ n: Vec3, _ occupancy: Occupancy) -> Float {
        let v = t - p
        let r2 = max(v.lengthSquared, 0.04)
        let l = v / r2.squareRoot()
        return occupancy.lineOfSight(from: p, normal: n, to: t, end: 0.30) * abs(n.dot(l)) / r2
    }

    /// A point on the window; u, v ∈ [−1, 1].
    static func windowPoint(_ w: LightSource.WindowPlane, _ u: Float, _ v: Float) -> Vec3 {
        w.center + w.axis * (u * w.halfWidth) + Vec3(0, v * w.halfHeight, 0)
    }

    /// The window's form factor seen from p (4×4 patches, line of sight per quadrant) times its radiance.
    static func windowGeometry(_ w: LightSource.WindowPlane, level: Float, _ p: Vec3, _ n: Vec3,
                               _ occupancy: Occupancy) -> Float {
        var vis: [Float] = [1, 1, 1, 1]
        for qi in 0..<2 {
            for qj in 0..<2 {
                let t = windowPoint(w, Float(qi) - 0.5, Float(qj) - 0.5)
                vis[qi * 2 + qj] = occupancy.lineOfSight(from: p, normal: n, to: t, end: 0.12)
            }
        }
        let dA = 4 * w.halfWidth * w.halfHeight / 16
        var sum: Float = 0
        for i in 0..<4 {
            for j in 0..<4 {
                let t = windowPoint(w, (Float(i) + 0.5) / 4 * 2 - 1, (Float(j) + 0.5) / 4 * 2 - 1)
                let v = t - p
                let r2 = max(v.lengthSquared, 0.04)
                let l = v / r2.squareRoot()
                sum += vis[(i / 2) * 2 + j / 2] * abs(n.dot(l)) * abs(l.dot(w.normal)) * dA / (.pi * r2)
            }
        }
        return level * sum
    }

    /// Light of a parallel beam `direction` entering through the window, per unit power, at p.
    static func sunGeometry(_ w: LightSource.WindowPlane, direction d: Vec3, inward: Vec3, _ p: Vec3, _ n: Vec3,
                            _ occupancy: Occupancy) -> Float {
        let depth = (p - w.center).dot(inward)
        let dn = d.dot(inward)
        guard depth > 0, dn > 1e-4 else { return 0 }
        let hit = p - d * (depth / dn)
        let h = hit - w.center
        guard abs(h.dot(w.axis)) < w.halfWidth, abs(h.y) < w.halfHeight else { return 0 }
        return occupancy.lineOfSight(from: p, normal: n, to: hit, end: 0.12) * abs(n.dot(d))
    }

    /// Directions of travel into the room: `elevations` degrees below the horizon, `azimuths` degrees from the
    /// window's inward normal.
    static func sunDirections(inward: Vec3, elevations: [Float], azimuths: [Float]) -> [Vec3] {
        let side = Vec3(0, 1, 0).cross(inward).normalized()
        var out: [Vec3] = []
        out.reserveCapacity(elevations.count * azimuths.count)
        for e in elevations {
            for a in azimuths {
                let er = e * .pi / 180, ar = a * .pi / 180
                let horizontal = inward * cos(ar) + side * sin(ar)
                out.append(horizontal * cos(er) - Vec3(0, 1, 0) * sin(er))
            }
        }
        return out
    }

    /// Direct sun through a window leaves a bright patch shaped like the window, with a sharp edge. Searches the
    /// directions light could come in from (every 3°, then every 1° around the best) for the patch brightest
    /// against a 25 cm ring around it. Accepted when the patch is at least twice as bright as the ring and as the
    /// room's median. Returns the direction of travel.
    static func findSun(_ w: LightSource.WindowPlane, inward: Vec3, points: [Vec3], normals: [Vec3],
                        luminance: [Float], median: Float) -> Vec3? {
        struct Cell {
            var depth: Float
            var u: Float
            var v: Float
            var normal: Vec3
            var y: Float
        }
        var cells: [Cell] = []
        cells.reserveCapacity(points.count)
        for i in points.indices where i < normals.count {
            let r = points[i] - w.center
            let depth = r.dot(inward)
            guard depth > 0.15 else { continue }
            cells.append(Cell(depth: depth, u: r.dot(w.axis), v: r.y, normal: normals[i], y: luminance[i]))
        }

        func best(_ directions: [Vec3]) -> (score: Float, direction: Vec3, inside: Float, ring: Float)? {
            var found: (score: Float, direction: Vec3, inside: Float, ring: Float)?
            for d in directions {
                let dn = d.dot(inward)
                guard dn > 1e-4 else { continue }
                let du = d.dot(w.axis), dv = d.y
                var ni = 0, nr = 0
                var si: Float = 0, sr: Float = 0
                for c in cells where abs(c.normal.dot(d)) > 0.25 {
                    let s = c.depth / dn
                    let u = abs(c.u - s * du), v = abs(c.v - s * dv)
                    if u < w.halfWidth && v < w.halfHeight {
                        ni += 1
                        si += c.y
                    } else if u < w.halfWidth + 0.25 && v < w.halfHeight + 0.25 {
                        nr += 1
                        sr += c.y
                    }
                }
                guard ni >= 25, nr >= 10 else { continue }
                let mi = si / Float(ni), mr = sr / Float(nr)
                let score = Float(ni) * (mi - mr)
                if found == nil || score > found!.score { found = (score, d, mi, mr) }
            }
            return found
        }

        let coarse = sunDirections(inward: inward, elevations: Array(stride(from: Float(2), through: 88, by: 3)),
                                   azimuths: Array(stride(from: Float(-84), through: 84, by: 3)))
        guard let first = best(coarse), first.score > 0 else { return nil }
        let side = Vec3(0, 1, 0).cross(inward).normalized()
        let d0 = first.direction
        let e0 = asin(min(max(-d0.y, -1), 1)) * 180 / .pi
        let a0 = atan2(d0.dot(side), d0.dot(inward)) * 180 / .pi
        let offsets: [Float] = [-3, -2, -1, 0, 1, 2, 3]
        let fine = sunDirections(inward: inward, elevations: offsets.map { e0 + $0 }, azimuths: offsets.map { a0 + $0 })
        guard let refined = best(fine), refined.inside >= 2 * refined.ring, refined.inside >= 2 * median else {
            return nil
        }
        return refined.direction
    }

    // MARK: Fit

    /// Robust log-space fit of y ≈ Σⱼ θⱼ gⱼ, θ ∈ [0, upper]; `g` holds columns, the last one the ambient (all 1).
    static func fitPowers(y: [Double], g: [[Double]], upper: [Double], sigma: Double = 0.4) -> [Double] {
        let k = g.count, n = y.count
        guard k >= 1, n > 0 else { return [Double](repeating: 0, count: k) }
        let logY = y.map { log(max($0, 1e-30)) }

        // Natural scale of each component: the light it would explain alone where it is strongest.
        var scale = [Double](repeating: 0, count: k)
        for j in 0..<(k - 1) {
            let positive = g[j].filter { $0 > 0 }
            guard !positive.isEmpty else { continue }
            let p90 = percentile(positive, 0.9)
            var ratios: [Double] = []
            for i in 0..<n where g[j][i] > 0 && g[j][i] >= p90 { ratios.append(y[i] / g[j][i]) }
            if !ratios.isEmpty { scale[j] = percentile(ratios, 0.5) }
        }
        scale[k - 1] = percentile(y, 0.25)

        var starts: [[Double]] = [linearStart(y: y, g: g)]
        for j in 0..<(k - 1) {
            var s = scale.map { 0.05 * $0 }
            s[j] = scale[j]
            s[k - 1] = 0.5 * scale[k - 1]
            starts.append(s)
        }
        starts.append(scale.map { 0.5 * $0 })

        var best = starts[0]
        var bestObjective = Double.infinity
        for start in starts {
            let theta = gaussNewton(logY: logY, g: g, start: start, upper: upper, sigma: sigma)
            let o = objective(logY: logY, g: g, theta: theta, sigma: sigma)
            if o < bestObjective {
                best = theta
                bestObjective = o
            }
        }
        return best
    }

    static func objective(logY: [Double], g: [[Double]], theta: [Double], sigma: Double) -> Double {
        var sum = 0.0
        for i in logY.indices {
            var m = 0.0
            for j in theta.indices { m += g[j][i] * theta[j] }
            guard m > 0 else { return .infinity }
            let r = (logY[i] - log(m)) / sigma
            sum += log1p(r * r)
        }
        return sum
    }

    static func gaussNewton(logY: [Double], g: [[Double]], start: [Double], upper: [Double], sigma: Double,
                            iterations: Int = 40) -> [Double] {
        let k = g.count, n = logY.count
        let floor = 1e-3 * exp(percentile(logY, 0.5))
        var theta = (0..<k).map { min(max(start[$0], 0), upper[$0]) }
        theta[k - 1] = max(theta[k - 1], floor)
        var jac = [Double](repeating: 0, count: k)
        for _ in 0..<iterations {
            var h = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
            var grad = [Double](repeating: 0, count: k)
            for i in 0..<n {
                var m = 0.0
                for j in 0..<k { m += g[j][i] * theta[j] }
                guard m > 0 else { continue }
                let r = logY[i] - log(m)
                let w = 1 / (1 + (r / sigma) * (r / sigma))
                for j in 0..<k { jac[j] = g[j][i] / m }
                for a in 0..<k {
                    grad[a] += w * r * jac[a]
                    for b in a..<k { h[a][b] += w * jac[a] * jac[b] }
                }
            }
            for a in 0..<k {
                for b in 0..<a { h[a][b] = h[b][a] }
                h[a][a] = h[a][a] * 1.001 + 1e-18
            }
            guard let step = solve(h, grad) else { break }
            for j in 0..<k { theta[j] = min(max(theta[j] + step[j], 0), upper[j]) }
            theta[k - 1] = max(theta[k - 1], floor)
        }
        return theta
    }

    /// Non-negative least squares of Σⱼ θⱼ gⱼ / y ≈ 1 (relative error), by coordinate descent.
    static func linearStart(y: [Double], g: [[Double]]) -> [Double] {
        let k = g.count, n = y.count
        var h = [[Double]](repeating: [Double](repeating: 0, count: k), count: k)
        var b = [Double](repeating: 0, count: k)
        for i in 0..<n {
            let inv = 1 / max(y[i], 1e-30)
            for a in 0..<k {
                let ga = g[a][i] * inv
                b[a] += ga
                for c in 0..<k { h[a][c] += ga * g[c][i] * inv }
            }
        }
        var x = [Double](repeating: 0, count: k)
        for _ in 0..<200 {
            for j in 0..<k where h[j][j] > 0 {
                var hx = 0.0
                for c in 0..<k { hx += h[j][c] * x[c] }
                x[j] = max(0, x[j] - (hx - b[j]) / h[j][j])
            }
        }
        return x
    }

    /// Gaussian elimination with partial pivoting.
    static func solve(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        let n = rhs.count
        var m = matrix, b = rhs
        for col in 0..<n {
            guard let pivot = (col..<n).max(by: { abs(m[$0][col]) < abs(m[$1][col]) }), abs(m[pivot][col]) > 1e-300
            else { return nil }
            m.swapAt(col, pivot)
            b.swapAt(col, pivot)
            for row in (col + 1)..<n {
                let f = m[row][col] / m[col][col]
                guard f != 0 else { continue }
                for c in col..<n { m[row][c] -= f * m[col][c] }
                b[row] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var s = b[row]
            for c in (row + 1)..<n { s -= m[row][c] * x[c] }
            x[row] = s / m[row][row]
        }
        return x.allSatisfy(\.isFinite) ? x : nil
    }

    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return s[min(s.count - 1, Int(Double(s.count - 1) * q))]
    }
}

/// Which 6 cm cells of the room hold a scanned surface, for line-of-sight tests.
struct Occupancy {
    let origin: Vec3
    let cell: Float
    let nx: Int, ny: Int, nz: Int
    private var filled: [Bool]

    init(points: [Vec3], cell preferred: Float = 0.06) {
        var lo = Vec3(repeating: .greatestFiniteMagnitude), hi = Vec3(repeating: -.greatestFiniteMagnitude)
        for p in points {
            lo = pointwiseMin(lo, p)
            hi = pointwiseMax(hi, p)
        }
        if points.isEmpty { lo = .zero; hi = .zero }
        lo -= Vec3(repeating: 0.2)
        hi += Vec3(repeating: 0.2)
        let extent = hi - lo
        let c = max(preferred, max(extent.x, max(extent.y, extent.z)) / 300)
        origin = lo
        cell = c
        nx = max(1, Int((extent.x / c).rounded(.up)))
        ny = max(1, Int((extent.y / c).rounded(.up)))
        nz = max(1, Int((extent.z / c).rounded(.up)))
        filled = [Bool](repeating: false, count: nx * ny * nz)
        for p in points {
            let q = (p - lo) / c
            let i = Int(q.x), j = Int(q.y), k = Int(q.z)
            guard i >= 0, j >= 0, k >= 0, i < nx, j < ny, k < nz else { continue }
            filled[(k * ny + j) * nx + i] = true
        }
    }

    func isFilled(_ p: Vec3) -> Bool {
        let q = (p - origin) / cell
        guard q.x >= 0, q.y >= 0, q.z >= 0 else { return false }
        let i = Int(q.x), j = Int(q.y), k = Int(q.z)
        guard i < nx, j < ny, k < nz else { return false }
        return filled[(k * ny + j) * nx + i]
    }

    /// 1 when the segment from just off the surface at p (on the side facing t) to t, stopping `end` short of t,
    /// crosses no scanned surface; otherwise `LightSplit.blockedLight`.
    func lineOfSight(from p: Vec3, normal n: Vec3, to t: Vec3, end: Float) -> Float {
        let side: Float = (t - p).dot(n) >= 0 ? 1 : -1
        let o = p + n * (side * LightSplit.surfaceOffset)
        let d = t - o
        let length = d.length
        let stop = length - end
        guard stop > 0 else { return 1 }
        let u = d / length
        var s: Float = 0
        while s < stop {
            if isFilled(o + u * s) { return LightSplit.blockedLight }
            s += LightSplit.marchStep
        }
        return 1
    }
}
