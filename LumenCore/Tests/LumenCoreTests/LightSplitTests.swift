import XCTest
@testable import LumenCore

/// A 3 × 2.5 × 3 m box room with a window in the wall z = 0, surface points every 5 cm with inward normals.
private func boxRoom() -> (points: [Vec3], normals: [Vec3]) {
    var points: [Vec3] = [], normals: [Vec3] = []
    let size = Vec3(3, 2.5, 3)
    let step: Float = 0.05
    for axis in 0..<3 {
        let others = [0, 1, 2].filter { $0 != axis }
        let nu = Int(size[others[0]] / step), nv = Int(size[others[1]] / step)
        for side in [Float(0), size[axis]] {
            for i in 0..<nu {
                for j in 0..<nv {
                    var p = Vec3.zero
                    p[axis] = side
                    p[others[0]] = (Float(i) + 0.5) * step
                    p[others[1]] = (Float(j) + 0.5) * step
                    // the window opening: no wall there (LiDAR sees through the glass)
                    if axis == 2, side == 0, p.x > 1.0, p.x < 2.2, p.y > 0.9, p.y < 2.1 { continue }
                    var n = Vec3.zero
                    n[axis] = side == 0 ? 1 : -1
                    points.append(p)
                    normals.append(n)
                }
            }
        }
    }
    return (points, normals)
}

final class LightSplitTests: XCTestCase {
    let window = LightSource(kind: .window, points: [Vec3(1.0, 0.9, 0), Vec3(2.2, 2.1, 0)])
    let warm = Vec3(1.6, 0.9, 0.45)       // camera RGB of lamp light (white balance locked at 5000 K)
    let cold = Vec3(0.75, 1.0, 1.45)      // dusk sky

    /// Sky light through the window at p (form factor, 8 × 8 patches).
    private func skyFormFactor(_ p: Vec3, _ n: Vec3) -> Float {
        let w = window.windowPlane!
        var sum: Float = 0
        for i in 0..<8 {
            for j in 0..<8 {
                let t = LightSplit.windowPoint(w, (Float(i) + 0.5) / 4 - 1, (Float(j) + 0.5) / 4 - 1)
                let d = t - p
                let d2 = max(d.lengthSquared, 0.01)
                let l = d / d2.squareRoot()
                sum += max(n.dot(l), 0) * abs(l.dot(w.normal)) * (1.2 * 1.2 / 64) / (.pi * d2)
            }
        }
        return sum
    }

    private func lampIrradiance(_ p: Vec3, _ n: Vec3, lamp: Vec3, power: Float) -> Float {
        let v = lamp - p
        let r2 = max(v.lengthSquared, 0.01)
        return power * max(n.dot(v / r2.squareRoot()), 0) / r2
    }

    /// Splits a room lit by a lamp (|cos| / r²) and by the sky through the window; returns the share of the
    /// lit light given to the window, and the true share.
    private func windowShare(lamp: Vec3, lampPower: Float, sky: Float) -> (estimate: Float, truth: Float) {
        let (points, normals) = boxRoom()
        let albedo: Float = 0.6
        var radiance: [Vec3] = []
        var fromWindow: [Float] = [], fromLamp: [Float] = []
        for (p, n) in zip(points, normals) {
            let lampLight = lampIrradiance(p, n, lamp: lamp, power: lampPower) / .pi
            let skyLight = sky * skyFormFactor(p, n)
            radiance.append((warm * lampLight + cold * skyLight) * albedo + Vec3(repeating: 0.0005))
            fromWindow.append(Colorimetry.luminance(cold) * skyLight)
            fromLamp.append(Colorimetry.luminance(warm) * lampLight)
        }
        let lum = radiance.map { Colorimetry.luminance($0) }
        let median = lum.sorted()[lum.count / 2]
        let sources = [window, LightSource(kind: .lamp, points: [lamp + Vec3(0, 0, 0.1)])]   // marked on its shade
        let lit = points.indices.filter { i in lum[i] > 1.5 * median && !sources.contains { $0.contains(points[i]) } }
        let measured = [SourceMeasurement(level: sky * Colorimetry.luminance(cold), color: cold, clipped: 0),
                        SourceMeasurement(level: 20 * median, color: nil, clipped: 1)]
        let r = LightSplit.split(positions: points, radiance: radiance, luminance: lum, lit: lit, sources: sources,
                                 shining: [true, true], measurements: measured)
        var estimate: Float = 0, truth: Float = 0, total: Float = 0
        for (i, v) in lit.enumerated() {
            let e = lum[v] - 1.5 * median
            estimate += e * r.shares[i * 2]
            truth += e * fromWindow[v] / max(fromWindow[v] + fromLamp[v], 1e-12)
            total += e
        }
        return (estimate / total, truth / total)
    }

    /// Dusk: a dim cold window and a warm lamp right beside it. The window shines, but the lamp's light stays the
    /// lamp's (the old split gave the window about 95% of it). The lamp's glow by the window is no sun patch.
    func testLampBesideADimWindowKeepsItsLight() {
        let shares = windowShare(lamp: Vec3(2.5, 1.3, 0.3), lampPower: 0.3, sky: 0.002)
        XCTAssertLessThan(shares.estimate, 0.05)
        XCTAssertEqual(shares.estimate, shares.truth, accuracy: 0.05)
    }

    /// A bright overcast sky with the same lamp on: both keep their own light.
    func testBrightWindowAndLampShareAsMeasured() {
        let shares = windowShare(lamp: Vec3(2.5, 1.3, 0.3), lampPower: 0.3, sky: 0.6)
        XCTAssertGreaterThan(shares.truth, 0.15)
        XCTAssertEqual(shares.estimate, shares.truth, accuracy: 0.06)
    }

    func testASingleShiningSourceTakesEverything() {
        let (points, normals) = boxRoom()
        let lamp = Vec3(2.5, 1.3, 0.3)
        let radiance = zip(points, normals).map { warm * lampIrradiance($0, $1, lamp: lamp, power: 0.3) + Vec3(repeating: 0.001) }
        let lum = radiance.map { Colorimetry.luminance($0) }
        let lit = Array(points.indices.prefix(50))
        let r = LightSplit.split(positions: points, radiance: radiance, luminance: lum, lit: lit,
                                 sources: [window, LightSource(kind: .lamp, points: [lamp])], shining: [false, true],
                                 measurements: [SourceMeasurement(level: 0), SourceMeasurement(level: 1)])
        XCTAssertTrue((0..<lit.count).allSatisfy { r.shares[$0 * 2] == 0 && r.shares[$0 * 2 + 1] == 1 })
    }

    func testFitRecoversPowers() {
        // y = 2 g0 + 0.5 g1 + 0.1, exactly.
        var g0: [Double] = [], g1: [Double] = [], y: [Double] = []
        for i in 0..<200 {
            let a = Double(i % 17) / 17, b = Double((i * 7) % 13) / 13
            g0.append(a)
            g1.append(b)
            y.append(2 * a + 0.5 * b + 0.1)
        }
        let theta = LightSplit.fitPowers(y: y, g: [g0, g1, [Double](repeating: 1, count: 200)],
                                         upper: [.infinity, .infinity, .infinity])
        XCTAssertEqual(theta[0], 2, accuracy: 0.01)
        XCTAssertEqual(theta[1], 0.5, accuracy: 0.01)
        XCTAssertEqual(theta[2], 0.1, accuracy: 0.01)
    }
}
