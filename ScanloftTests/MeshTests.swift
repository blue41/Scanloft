import CoreImage
import SceneKit
import XCTest
@testable import Scanloft

final class MeshIOTests: XCTestCase {
    /// A unit quad in the XY plane, two triangles facing +Z.
    private func quad(colored: Bool = true) -> MeshData {
        var m = MeshData()
        m.positions = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)]
        m.indices = [0, 1, 2, 0, 2, 3]
        if colored { m.colors = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 1, 1)] }
        m.recomputeNormals()
        return m
    }

    func testBoundsAreaAndNormals() {
        let m = quad()
        XCTAssertEqual(m.bounds?.size, SIMD3(1, 1, 0))
        XCTAssertEqual(m.surfaceArea, 1, accuracy: 1e-6)
        for n in m.normals { XCTAssertEqual(n.z, 1, accuracy: 1e-6) }
    }

    func testPLYRoundTripKeepsGeometryAndColour() throws {
        let m = quad()
        let back = try MeshIO.readPLY(MeshIO.plyData(m))
        XCTAssertEqual(back.positions, m.positions)
        XCTAssertEqual(back.indices, m.indices)
        XCTAssertEqual(back.normals.count, 4)
        XCTAssertEqual(back.colors, m.colors) // exact: all components are 0 or 1
    }

    func testPLYRoundTripWithoutOptionalChannels() throws {
        var m = quad(colored: false)
        m.normals = []
        let back = try MeshIO.readPLY(MeshIO.plyData(m))
        XCTAssertEqual(back.positions, m.positions)
        XCTAssertFalse(back.hasColors)
        XCTAssertFalse(back.hasNormals)
    }

    func testReadsASCIIPLYWithQuadFace() throws {
        let text = """
        ply
        format ascii 1.0
        element vertex 4
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        element face 1
        property list uchar int vertex_indices
        end_header
        0 0 0 255 0 0
        1 0 0 0 255 0
        1 1 0 0 0 255
        0 1 0 255 255 255
        4 0 1 2 3

        """
        let m = try MeshIO.readPLY(Data(text.utf8))
        XCTAssertEqual(m.vertexCount, 4)
        XCTAssertEqual(m.indices, [0, 1, 2, 0, 2, 3]) // the quad is fan-triangulated
        XCTAssertEqual(m.colors[1], SIMD3(0, 1, 0))
    }

    func testRejectsGarbageAndTruncatedPLY() {
        XCTAssertThrowsError(try MeshIO.readPLY(Data("hello".utf8)))
        let full = MeshIO.plyData(quad())
        XCTAssertThrowsError(try MeshIO.readPLY(full.prefix(full.count - 5)))
    }

    func testOBJHasOneBasedFacesAndVertexColours() {
        let text = String(decoding: MeshIO.objData(quad(), name: "Quad"), as: UTF8.self)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.hasPrefix("v ") }.count, 4)
        XCTAssertEqual(lines.filter { $0.hasPrefix("vn ") }.count, 4)
        XCTAssertEqual(lines.filter { $0.hasPrefix("f ") }.map(String.init), ["f 1//1 2//2 3//3", "f 1//1 3//3 4//4"])
        XCTAssertTrue(lines.contains("v 1.0 0.0 0.0 0.0000 1.0000 0.0000"))
    }

    func testSTLLayout() {
        let data = MeshIO.stlData(quad())
        XCTAssertEqual(data.count, 84 + 2 * 50)
        let count = data.subdata(in: 80..<84).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(count, 2)
        // First facet normal is +Z.
        let nz = data.subdata(in: 92..<96).withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        XCTAssertEqual(nz, 1, accuracy: 1e-6)
    }

    func testAppendTransformsAndReindexes() {
        var a = quad()
        var shift = matrix_identity_float4x4
        shift.columns.3 = SIMD4(10, 0, 0, 1)
        a.append(quad(colored: false), transform: shift)
        XCTAssertEqual(a.vertexCount, 8)
        XCTAssertEqual(Array(a.indices.suffix(6)), [4, 5, 6, 4, 6, 7])
        XCTAssertEqual(a.positions[5], SIMD3(11, 0, 0))
        XCTAssertEqual(a.colors.count, 8) // uncoloured part is padded with the default colour
        XCTAssertEqual(a.colors[7], MeshData.defaultColor)
    }

    func testSanitizeDropsBadTriangles() {
        var m = quad()
        m.indices += [0, 0, 1, 0, 1, 99]
        m.sanitize()
        XCTAssertEqual(m.indices, [0, 1, 2, 0, 2, 3])
    }

    func testBufferReaderHonoursStrideAndIndexWidth() {
        // Two vec3s packed with a 16-byte stride (4 bytes of padding each).
        let floats: [Float] = [1, 2, 3, 99, 4, 5, 6, 99]
        let v = floats.withUnsafeBytes { MeshBufferReader.vec3($0.baseAddress!, count: 2, stride: 16) }
        XCTAssertEqual(v, [SIMD3(1, 2, 3), SIMD3(4, 5, 6)])
        let shorts: [UInt16] = [7, 8, 9]
        let i = shorts.withUnsafeBytes { MeshBufferReader.indices($0.baseAddress!, count: 3, bytesPerIndex: 2) }
        XCTAssertEqual(i, [7, 8, 9])
    }
}

final class VertexColorizerTests: XCTestCase {
    /// A 100×100 image: left half red, right half blue. Camera at the origin looking down −Z.
    private func keyframe(transform: simd_float4x4 = matrix_identity_float4x4) -> VertexColorizer.Keyframe {
        var rgba = [UInt8](repeating: 255, count: 100 * 100 * 4)
        for y in 0..<100 {
            for x in 0..<100 {
                let o = (y * 100 + x) * 4
                rgba[o] = x < 50 ? 255 : 0
                rgba[o + 1] = 0
                rgba[o + 2] = x < 50 ? 0 : 255
            }
        }
        var k = matrix_identity_float3x3
        k.columns.0.x = 100
        k.columns.1.y = 100
        k.columns.2 = SIMD3(50, 50, 1)
        return VertexColorizer.Keyframe(width: 100, height: 100, rgba: rgba, intrinsics: k, cameraTransform: transform)
    }

    func testProjectsLeftAndRightOfTheOpticalAxis() {
        let positions: [SIMD3<Float>] = [SIMD3(-0.2, 0, -1), SIMD3(0.2, 0, -1)]
        let normals: [SIMD3<Float>] = [SIMD3(0, 0, 1), SIMD3(0, 0, 1)]
        let colors = VertexColorizer.colorize(positions: positions, normals: normals, keyframes: [keyframe()])
        XCTAssertEqual(colors[0], SIMD3(1, 0, 0)) // camera-left lands in the red half
        XCTAssertEqual(colors[1], SIMD3(0, 0, 1))
    }

    func testSkipsPointsBehindOutsideOrFacingAway() {
        let fallback = SIMD3<Float>(0.5, 0.5, 0.5)
        let positions: [SIMD3<Float>] = [SIMD3(0.2, 0, 1), SIMD3(5, 0, -1), SIMD3(0.2, 0, -1)]
        let normals: [SIMD3<Float>] = [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, -1)]
        let colors = VertexColorizer.colorize(positions: positions, normals: normals, keyframes: [keyframe()], fallback: fallback)
        XCTAssertEqual(colors, [fallback, fallback, fallback])
    }

    func testRespectsCameraPose() {
        // Move the camera 1 m to the right: a point at x = 0.8 is now left of the axis.
        var pose = matrix_identity_float4x4
        pose.columns.3 = SIMD4(1, 0, 0, 1)
        let colors = VertexColorizer.colorize(positions: [SIMD3(0.8, 0, -1)], normals: [SIMD3(0, 0, 1)], keyframes: [keyframe(transform: pose)])
        XCTAssertEqual(colors[0], SIMD3(1, 0, 0))
    }

    func testKeyframeConversionKeepsTopLeftOriginAndScalesIntrinsics() throws {
        // 8×4 BGRA buffer: top-left quadrant red, everything else blue.
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 8, 4, kCVPixelFormatType_32BGRA, attrs, &buffer)
        let pb = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<4 {
            for x in 0..<8 {
                let p = base.advanced(by: y * rowBytes + x * 4).assumingMemoryBound(to: UInt8.self)
                let red = x < 4 && y < 2
                p[0] = red ? 0 : 255 // B
                p[1] = 0             // G
                p[2] = red ? 255 : 0 // R
                p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var k = matrix_identity_float3x3
        k.columns.0.x = 8
        k.columns.1.y = 8
        k.columns.2 = SIMD3(4, 2, 1)
        let frame = try XCTUnwrap(LiDARScanController.makeKeyframe(
            pixelBuffer: pb, intrinsics: k, cameraTransform: matrix_identity_float4x4, targetWidth: 4,
            context: CIContext(options: [.workingColorSpace: NSNull()])))
        XCTAssertEqual(frame.width, 4)
        XCTAssertEqual(frame.height, 2)
        XCTAssertEqual(frame.intrinsics.columns.0.x, 4, accuracy: 1e-5)
        XCTAssertEqual(frame.intrinsics.columns.2.x, 2, accuracy: 1e-5)
        XCTAssertEqual(frame.intrinsics.columns.2.y, 1, accuracy: 1e-5)
        // Row 0 of the output must be the TOP of the camera image.
        XCTAssertGreaterThan(frame.rgba[0], 200)      // top-left: red
        XCTAssertLessThan(frame.rgba[2], 60)
        let bottomLeft = (1 * 4 + 0) * 4
        XCTAssertLessThan(frame.rgba[bottomLeft], 60) // bottom-left: blue
        XCTAssertGreaterThan(frame.rgba[bottomLeft + 2], 200)
    }
}

final class VertexColorBakerTests: XCTestCase {
    func testAtlasHoldsEveryTriangle() {
        for count in [1, 2, 255, 256, 257, 23_000, 400_000] {
            let (w, h) = VertexColorBaker.atlasSize(triangles: count)
            XCTAssertGreaterThanOrEqual((w / 4) * (h / 4), count, "\(count)")
            XCTAssertLessThanOrEqual(w, 4096)
        }
    }

    func testCornersSampleTheirVertexColours() {
        var m = MeshData()
        m.positions = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)]
        m.colors = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 1, 1)]
        m.indices = [0, 1, 2, 0, 2, 3]
        m.recomputeNormals()
        let baked = VertexColorBaker.bake(m)
        XCTAssertEqual(baked.positions.count, 6)
        XCTAssertEqual(baked.normals.count, 6)
        XCTAssertEqual(baked.rgba.count, baked.width * baked.height * 4)

        // Nearest texel under each UV must hold exactly that corner's colour.
        func texel(_ uv: SIMD2<Float>) -> SIMD3<Float> {
            let x = Int(uv.x * Float(baked.width)), y = Int(uv.y * Float(baked.height))
            let o = (y * baked.width + x) * 4
            return SIMD3(Float(baked.rgba[o]), Float(baked.rgba[o + 1]), Float(baked.rgba[o + 2])) / 255
        }
        for (corner, index) in m.indices.enumerated() {
            XCTAssertEqual(texel(baked.uvs[corner]), m.colors[Int(index)], "corner \(corner)")
            XCTAssertEqual(baked.positions[corner], m.positions[Int(index)])
        }
        // The two triangles must not share texels.
        XCTAssertNotEqual(Int(baked.uvs[0].x * Float(baked.width)) / 4, Int(baked.uvs[3].x * Float(baked.width)) / 4)
    }
}

final class MeasureSessionTests: XCTestCase {
    func testLiveDistanceSegmentsAndTotal() {
        var session = MeasureSession()
        XCTAssertFalse(session.canAddPoint, "no surface under the crosshair yet")
        XCTAssertFalse(session.addLivePoint())
        XCTAssertNil(session.liveDistance)

        session.live = SIMD3(0, 0, 0)
        XCTAssertTrue(session.addLivePoint())
        XCTAssertEqual(session.liveDistance, 0)

        // Moving the crosshair changes the live reading without placing anything.
        session.live = SIMD3(3, 0, 4)
        XCTAssertEqual(session.liveDistance!, 5, accuracy: 1e-6)
        XCTAssertEqual(session.total, 0)
        XCTAssertTrue(session.segmentLengths.isEmpty)

        XCTAssertTrue(session.addLivePoint())
        session.live = SIMD3(3, 2, 4)
        XCTAssertTrue(session.addLivePoint())
        XCTAssertEqual(session.segmentLengths, [5, 2])
        XCTAssertEqual(session.total, 7, accuracy: 1e-6)

        // Losing the surface hides the live reading but keeps what was measured.
        session.live = nil
        XCTAssertNil(session.liveDistance)
        XCTAssertFalse(session.canAddPoint)
        XCTAssertEqual(session.total, 7, accuracy: 1e-6)
    }

    func testUndoClearAndTrackingCorrections() {
        var session = MeasureSession()
        for x in [Float(0), 1, 3] {
            session.live = SIMD3(x, 0, 0)
            session.addLivePoint()
        }
        XCTAssertEqual(session.segmentLengths, [1, 2])

        // ARKit refines the middle anchor: both neighbouring segments follow.
        session.move(1, to: SIMD3(1.5, 0, 0))
        XCTAssertEqual(session.segmentLengths, [1.5, 1.5])
        session.move(9, to: SIMD3(9, 9, 9)) // out of range: ignored
        XCTAssertEqual(session.points.count, 3)

        session.undo()
        XCTAssertEqual(session.segmentLengths, [1.5])
        session.clear()
        XCTAssertTrue(session.points.isEmpty)
        XCTAssertEqual(session.total, 0)
        session.undo() // nothing to undo: no crash
    }

    func testPointLimit() {
        var session = MeasureSession()
        session.live = SIMD3(0, 0, 0)
        for _ in 0..<MeasureSession.maxPoints { XCTAssertTrue(session.addLivePoint()) }
        XCTAssertFalse(session.canAddPoint)
        XCTAssertFalse(session.addLivePoint())
        XCTAssertEqual(session.points.count, MeasureSession.maxPoints)
    }

    func testInFrontOfCamera() {
        // Identity camera looks down −Z.
        XCTAssertTrue(MeasureSession.isInFront(SIMD3(0, 0, -1), of: matrix_identity_float4x4))
        XCTAssertFalse(MeasureSession.isInFront(SIMD3(0, 0, 1), of: matrix_identity_float4x4))
        // Camera moved to z = −5 and turned around (180° about Y): it now looks down +Z.
        var turned = matrix_identity_float4x4
        turned.columns.0 = SIMD4(-1, 0, 0, 0)
        turned.columns.2 = SIMD4(0, 0, -1, 0)
        turned.columns.3 = SIMD4(0, 0, -5, 1)
        XCTAssertTrue(MeasureSession.isInFront(SIMD3(0, 0, 0), of: turned))
        XCTAssertFalse(MeasureSession.isInFront(SIMD3(0, 0, -9), of: turned))
    }
}

final class RoomSummaryTests: XCTestCase {
    /// A transform whose local axes are the given world directions.
    private func frame(x: SIMD3<Float>, y: SIMD3<Float>, z: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(0, 0, 0, 1))
    }

    func testUprightFindsHeightWhicheverLocalAxisPointsUp() {
        let size = SIMD3<Float>(4, 2.5, 0.1)
        // Local Y up (the usual case).
        var box = RoomSummarizer.upright(size, matrix_identity_float4x4)
        XCTAssertEqual([box.width, box.height, box.depth], [4, 2.5, 0.1])
        // Same box described with local X pointing up instead.
        box = RoomSummarizer.upright(SIMD3(2.5, 4, 0.1), frame(x: SIMD3(0, 1, 0), y: SIMD3(1, 0, 0), z: SIMD3(0, 0, 1)))
        XCTAssertEqual([box.width, box.height, box.depth], [4, 2.5, 0.1])
        // A wall rotated 30° about the vertical keeps its length and height.
        let c = Float(cos(Double.pi / 6)), s = Float(sin(Double.pi / 6))
        box = RoomSummarizer.upright(size, frame(x: SIMD3(c, 0, -s), y: SIMD3(0, 1, 0), z: SIMD3(s, 0, c)))
        XCTAssertEqual([box.width, box.height, box.depth], [4, 2.5, 0.1])
    }

    func testPolygonAreaIsPlaneIndependent() {
        let lShape: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(4, 0, 0), SIMD3(4, 2, 0), SIMD3(2, 2, 0), SIMD3(2, 3, 0), SIMD3(0, 3, 0)]
        XCTAssertEqual(RoomSummarizer.polygonArea(lShape), 10, accuracy: 1e-4)
        // Same outline lying in the XZ plane, and shifted away from the origin.
        let moved = lShape.map { SIMD3<Float>($0.x + 7, 3, $0.y - 5) }
        XCTAssertEqual(RoomSummarizer.polygonArea(moved), 10, accuracy: 1e-3)
        XCTAssertEqual(RoomSummarizer.polygonArea(Array(lShape.reversed())), 10, accuracy: 1e-4)
        XCTAssertEqual(RoomSummarizer.polygonArea([SIMD3(0, 0, 0), SIMD3(1, 0, 0)]), 0)
    }

    func testSummaryTotalsAndLabels() {
        let id = matrix_identity_float4x4
        let flat = frame(x: SIMD3(1, 0, 0), y: SIMD3(0, 0, 1), z: SIMD3(0, 1, 0))
        let summary = RoomSummarizer.summarize(
            surfaces: [
                .init(kind: .wall, dimensions: SIMD3(4, 2.4, 0), transform: id),
                .init(kind: .wall, dimensions: SIMD3(3, 2.6, 0), transform: id),
                .init(kind: .door, dimensions: SIMD3(0.9, 2.0, 0), transform: id),
                .init(kind: .window, dimensions: SIMD3(1.2, 1.1, 0), transform: id),
                // One rectangular floor (falls back to its box) and one outlined floor.
                .init(kind: .floor, dimensions: SIMD3(4, 3, 0), transform: flat),
                .init(kind: .floor, dimensions: SIMD3(9, 9, 0), transform: flat,
                      polygon: [SIMD3(0, 0, 0), SIMD3(2, 0, 0), SIMD3(2, 1, 0), SIMD3(0, 1, 0)]),
            ],
            objects: [
                .init(label: "Chair", dimensions: SIMD3(0.5, 0.9, 0.6), transform: id),
                .init(label: "Table", dimensions: SIMD3(1.6, 0.75, 0.8), transform: id),
                .init(label: "Chair", dimensions: SIMD3(0.5, 0.9, 0.6), transform: id),
            ])
        XCTAssertEqual(summary.floorArea!, 14, accuracy: 1e-4)
        XCTAssertEqual(summary.ceilingHeight, 2.6)
        XCTAssertEqual(summary.wallLength, 7)
        XCTAssertEqual(summary.walls.map(\.label), ["Wall 1", "Wall 2"])
        XCTAssertEqual(summary.doors.first?.height, 2.0)
        XCTAssertEqual(summary.furniture.map(\.label), ["Chair 1", "Table", "Chair 2"])
        XCTAssertEqual(summary.furniture[1].width, 1.6)
        XCTAssertEqual(summary.furniture[1].depth, 0.8)
        XCTAssertEqual(RoomDimensionsSheet.size(summary.furniture[1], imperial: false), "1.60 m × 80.0 cm × 75.0 cm")
    }

    func testNoFloorMeansNoAreaAndEmptySummaryIsEmpty() {
        let wallsOnly = RoomSummarizer.summarize(
            surfaces: [.init(kind: .wall, dimensions: SIMD3(4, 2.4, 0), transform: matrix_identity_float4x4)], objects: [])
        XCTAssertNil(wallsOnly.floorArea)
        XCTAssertFalse(wallsOnly.isEmpty)
        XCTAssertTrue(RoomSummarizer.summarize(surfaces: [], objects: []).isEmpty)
    }

    func testFloorAreaFallbackIgnoresOrientation() {
        // The same 4 × 3 floor, described with three different local-axis conventions.
        let flat = frame(x: SIMD3(1, 0, 0), y: SIMD3(0, 0, 1), z: SIMD3(0, 1, 0))
        for (dimensions, transform) in [(SIMD3<Float>(4, 3, 0), flat), (SIMD3<Float>(4, 3, 0), matrix_identity_float4x4),
                                        (SIMD3<Float>(4, 0, 3), matrix_identity_float4x4)] {
            let summary = RoomSummarizer.summarize(
                surfaces: [.init(kind: .floor, dimensions: dimensions, transform: transform)], objects: [])
            XCTAssertEqual(summary.floorArea, 12)
        }
    }

    func testAreaFormatting() {
        XCTAssertEqual(LengthFormat.area(10.8, imperial: false), "10.80 m²")
        XCTAssertEqual(LengthFormat.area(10.8, imperial: true), "116.3 sq ft")
    }

    func testDemoRoomSummaryMatchesItsMesh() {
        let sample = SampleFactory.sample(2)
        let summary = try! XCTUnwrap(sample.roomSummary)
        let size = sample.mesh.bounds!.size
        XCTAssertEqual(summary.floorArea!, size.x * size.z, accuracy: 0.01)
        XCTAssertEqual(summary.ceilingHeight!, size.y, accuracy: 0.01)
        XCTAssertEqual(summary.walls.map(\.width), [size.x, size.z])
        XCTAssertNil(SampleFactory.sample(0).roomSummary)
    }
}

final class SampleAndSceneTests: XCTestCase {
    func testSamplesAreWellFormedAndFaceOutward() {
        for index in 0..<SampleFactory.count {
            let sample = SampleFactory.sample(index)
            let m = sample.mesh
            XCTAssertGreaterThan(m.triangleCount, 1000, sample.name)
            XCTAssertTrue(m.hasColors && m.hasNormals, sample.name)
            XCTAssertEqual(m.indices.max().map(Int.init) ?? 0, m.vertexCount - 1, sample.name)
            XCTAssertEqual(m.bounds!.min.y, 0, accuracy: 0.02, sample.name)
        }
        // Closed, outward-wound surfaces have positive signed volume.
        for index in 0..<2 {
            let m = SampleFactory.sample(index).mesh
            var volume: Float = 0
            var i = 0
            while i < m.indices.count {
                let a = m.positions[Int(m.indices[i])], b = m.positions[Int(m.indices[i + 1])], c = m.positions[Int(m.indices[i + 2])]
                volume += simd_dot(a, simd_cross(b, c)) / 6
                i += 3
            }
            XCTAssertGreaterThan(volume, 0.001)
        }
    }

    func testSceneKitRoundTripPreservesMesh() {
        let m = SampleFactory.sample(1).mesh
        let back = MeshData(flattening: m.makeNode())
        XCTAssertEqual(back.vertexCount, m.vertexCount)
        XCTAssertEqual(back.indices, m.indices)
        XCTAssertEqual(back.colors.count, m.colors.count)
        XCTAssertEqual(back.colors[100].x, m.colors[100].x, accuracy: 1e-3) // sRGB survives the linear round trip
        XCTAssertEqual(back.colors[100].z, m.colors[100].z, accuracy: 1e-3)
        XCTAssertEqual(back.positions[100], m.positions[100])
    }

    func testFlatteningAppliesNodeTransformsAcrossTheHierarchy() {
        // A 1×1 quad, scaled to 1×2 and moved +5 in X by a parent node.
        var quad = MeshData()
        quad.positions = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0)]
        quad.indices = [0, 1, 2, 0, 2, 3]
        let child = quad.makeNode()
        child.scale = SCNVector3(1, 2, 1)
        let parent = SCNNode()
        parent.position = SCNVector3(5, 0, 0)
        parent.addChildNode(child)
        let root = SCNNode()
        root.addChildNode(parent)
        root.addChildNode(quad.makeNode())

        let m = MeshData(flattening: root)
        XCTAssertEqual(m.triangleCount, 4)
        XCTAssertEqual(m.bounds!.min, SIMD3(0, 0, 0))
        XCTAssertEqual(m.bounds!.max, SIMD3(6, 2, 0))
    }
}

@MainActor
final class StoreAndExportTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("StoreTests-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAddPersistRenameDelete() throws {
        let store = CaptureStore(root: root)
        let sample = SampleFactory.sample(0)
        let capture = try store.add(mesh: sample.mesh, name: sample.name, kind: .sample)
        XCTAssertEqual(capture.triangleCount, sample.mesh.triangleCount)
        XCTAssertEqual(capture.size[1], sample.mesh.bounds!.size.y, accuracy: 1e-5)
        XCTAssertGreaterThan(capture.byteCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.modelURL(for: capture).path))

        // The thumbnail must be a real render, not a blank frame.
        let thumb = try XCTUnwrap(UIImage(contentsOfFile: store.thumbnailURL(for: capture).path))
        XCTAssertEqual(thumb.size.width * thumb.scale, 640)

        // Room dimensions live in a sidecar file: absent for ordinary captures, restored for rooms.
        XCTAssertNil(store.roomSummary(for: capture))
        let room = SampleFactory.sample(2)
        let roomCapture = try store.add(mesh: room.mesh, name: room.name, kind: .sample, roomSummary: room.roomSummary)
        XCTAssertEqual(CaptureStore(root: root).roomSummary(for: roomCapture), room.roomSummary)
        store.delete(roomCapture.id)

        store.rename(capture.id, to: "  Renamed  ")
        let reopened = CaptureStore(root: root)
        XCTAssertEqual(reopened.captures.map(\.name), ["Renamed"])
        XCTAssertEqual(reopened.suggestedName(for: .lidar), "Scan 1")

        reopened.delete(capture.id)
        XCTAssertTrue(CaptureStore(root: root).captures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(for: capture.id).path))
    }

    func testExportsEveryFormatAndUSDZReimports() throws {
        let store = CaptureStore(root: root)
        let sample = SampleFactory.sample(1)
        let capture = try store.add(mesh: sample.mesh, name: "Vase / test", kind: .sample)
        let source = store.modelURL(for: capture)

        for format in ExportFormat.allCases {
            let url = try ModelExporter.export(name: capture.name, source: source, format: format)
            XCTAssertEqual(url.lastPathComponent, "Vase---test.\(format.rawValue)")
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
            XCTAssertGreaterThan(size, 10_000, format.rawValue)
        }

        // A USDZ produced by the exporter can be imported back as a capture (the path
        // Object Capture and RoomPlan results take) with the same geometry.
        let usdz = try ModelExporter.export(name: capture.name, source: source, format: .usdz)
        let imported = try store.add(usdzAt: usdz, name: "Imported", kind: .photo)
        XCTAssertEqual(imported.modelFile, "model.usdz")
        XCTAssertEqual(imported.triangleCount, sample.mesh.triangleCount)
        XCTAssertEqual(imported.size[1], sample.mesh.bounds!.size.y, accuracy: 0.01)

        // Colour must travel as an embedded texture, because AR Quick Look ignores vertex colours.
        let content = try XCTUnwrap(SceneStage.contentNode(in: ModelLoader.load(url: usdz).scene))
        var texturedMaterials = 0
        content.enumerateHierarchy { node, _ in
            for material in node.geometry?.materials ?? [] where !(material.diffuse.contents is UIColor) && material.diffuse.contents != nil {
                texturedMaterials += 1
            }
            if let geometry = node.geometry { XCTAssertFalse(geometry.sources(for: .texcoord).isEmpty) }
        }
        XCTAssertGreaterThan(texturedMaterials, 0)

        // ...and converted on to a geometry-only format.
        let obj = try ModelExporter.export(name: "Imported", source: store.modelURL(for: imported), format: .obj)
        let text = try String(contentsOf: obj, encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").filter { $0.hasPrefix("f ") }.count, sample.mesh.triangleCount)
    }
}

final class AnnotationTests: XCTestCase {
    private let bounds = MeshData.Bounds(min: SIMD3(-1, 0, -2), max: SIMD3(3, 2.5, 2))

    func testBoundsDimensionsAreDrawnAndLabelled() {
        let set = AnnotationLayout.build(bounds: bounds, annotations: CaptureAnnotations(), room: nil, showDimensions: true)
        XCTAssertEqual(set.lines.count, 12)
        XCTAssertTrue(set.lines.allSatisfy { $0.kind == .bounds })
        XCTAssertEqual(set.labels.compactMap(\.length).sorted(), [2.5, 4, 4])
        // Every label sits on the middle of the edge it describes.
        for label in set.labels {
            XCTAssertEqual(label.position, (label.a! + label.b!) / 2)
            XCTAssertEqual(simd_distance(label.a!, label.b!), label.length!, accuracy: 1e-6)
        }
        XCTAssertTrue(AnnotationLayout.build(bounds: bounds, annotations: CaptureAnnotations(), room: nil, showDimensions: false).lines.isEmpty)
        XCTAssertTrue(AnnotationLayout.build(bounds: nil, annotations: CaptureAnnotations(), room: nil, showDimensions: true).lines.isEmpty)
    }

    func testMeasurementsAndItemsShowEvenWithDimensionsOff() {
        var annotations = CaptureAnnotations()
        annotations.measurements.append(SavedMeasurement(a: SIMD3(0, 0, 0), b: SIMD3(0, 3, 4)))
        annotations.items.append(PlacedItem(name: "Sofa", size: SIMD3(2, 0.8, 0.9), position: SIMD3(1, 0, 1)))
        let set = AnnotationLayout.build(bounds: bounds, annotations: annotations, room: nil, showDimensions: false)
        XCTAssertEqual(set.lines.filter { $0.kind == .measurement }.count, 1)
        XCTAssertEqual(set.labels.first { $0.kind == .measurement }?.length, 5)
        XCTAssertEqual(set.lines.filter { $0.kind == .item }.count, 12)
        let itemLabels = set.labels.filter { $0.kind == .item }
        for (length, expected) in zip(itemLabels.compactMap(\.length).sorted(), [Float(0.8), 0.9, 2]) {
            XCTAssertEqual(length, expected, accuracy: 1e-5)
        }
        XCTAssertEqual(itemLabels.compactMap(\.text), ["Sofa"])
        XCTAssertEqual(itemLabels.first { $0.text != nil }?.position, SIMD3(1, 0.8, 1))
    }

    func testItemCornersFollowSizePositionAndRotation() {
        var item = PlacedItem(name: "Box", size: SIMD3(2, 1, 4), position: SIMD3(10, 0.5, 20))
        var corners = item.corners
        XCTAssertEqual(corners[0], SIMD3(9, 0.5, 18))
        XCTAssertEqual(corners[7], SIMD3(11, 1.5, 22))
        // Opposite corners stay the diagonal apart however the box is turned.
        item.yaw = 1.1
        corners = item.corners
        XCTAssertEqual(simd_distance(corners[0], corners[7]), simd_length(SIMD3<Float>(2, 1, 4)), accuracy: 1e-5)
        // A quarter turn swaps the footprint: 2 wide × 4 deep becomes 4 × 2 in the room.
        item.yaw = .pi / 2
        corners = item.corners
        let xs = corners.map(\.x), zs = corners.map(\.z)
        XCTAssertEqual(xs.max()! - xs.min()!, 4, accuracy: 1e-5)
        XCTAssertEqual(zs.max()! - zs.min()!, 2, accuracy: 1e-5)
        XCTAssertEqual(corners.map(\.y).min()!, 0.5, accuracy: 1e-6)
        // Edge lengths drawn for the item equal the sizes that were typed in.
        let set = AnnotationLayout.build(bounds: nil, annotations: CaptureAnnotations(items: [item]), room: nil, showDimensions: false)
        for (length, expected) in zip(set.labels.compactMap(\.length), [Float(2), 4, 1]) {
            XCTAssertEqual(length, expected, accuracy: 1e-5)
        }
    }

    func testWallLengthsAreDrawnOnlyWhereTheyLieOnTheModel() throws {
        let sample = SampleFactory.sample(2)
        let room = try XCTUnwrap(sample.roomSummary)
        let meshBounds = try XCTUnwrap(sample.mesh.bounds)

        // The demo room's walls are recorded where the mesh's walls really are.
        let back = try XCTUnwrap(room.walls.first)
        XCTAssertEqual(back.start, SIMD3(-1.8, 2.4, -1.5))
        XCTAssertEqual(back.end, SIMD3(1.8, 2.4, -1.5))
        let left = room.walls[1]
        XCTAssertEqual(left.start!.x, -1.8, accuracy: 1e-5)
        XCTAssertEqual(abs(left.end!.z - left.start!.z), 3.0, accuracy: 1e-5)

        let set = AnnotationLayout.build(bounds: meshBounds, annotations: CaptureAnnotations(), room: room, showDimensions: true)
        XCTAssertEqual(set.labels.filter { $0.kind == .wall }.compactMap(\.length), [3.6, 3.0])

        // A summary whose coordinates do not match the model is left to the list view.
        let elsewhere = MeshData.Bounds(min: SIMD3(50, 0, 50), max: SIMD3(54, 3, 54))
        XCTAssertTrue(AnnotationLayout.build(bounds: elsewhere, annotations: CaptureAnnotations(), room: room, showDimensions: true)
            .lines.filter { $0.kind == .wall }.isEmpty)
    }

    func testTopEdgeIsIndependentOfLocalAxisNaming() {
        // The same 4 m wall centred at (1, 1.25, 2) running along world Z, described two ways.
        var alongLocalX = matrix_identity_float4x4
        alongLocalX.columns.0 = SIMD4(0, 0, 1, 0)
        alongLocalX.columns.2 = SIMD4(-1, 0, 0, 0)
        alongLocalX.columns.3 = SIMD4(1, 1.25, 2, 1)
        var alongLocalZ = matrix_identity_float4x4
        alongLocalZ.columns.3 = SIMD4(1, 1.25, 2, 1)
        for (dimensions, transform) in [(SIMD3<Float>(4, 2.5, 0), alongLocalX), (SIMD3<Float>(0, 2.5, 4), alongLocalZ)] {
            let edge = RoomSummarizer.topEdge(dimensions, transform)
            let ends = [edge.start, edge.end].sorted { $0.z < $1.z }
            XCTAssertEqual(ends[0], SIMD3(1, 2.5, 0))
            XCTAssertEqual(ends[1], SIMD3(1, 2.5, 4))
        }
    }

    func testSidecarsRoundTripAndOldRoomFilesStillLoad() throws {
        var annotations = CaptureAnnotations()
        annotations.measurements.append(SavedMeasurement(a: SIMD3(0, 1, 2), b: SIMD3(3, 4, 5)))
        annotations.items.append(PlacedItem(name: "Bed", size: SIMD3(1.6, 0.5, 2), position: SIMD3(0, 0, 0), yaw: 0.5))
        let decoded = try JSONDecoder().decode(CaptureAnnotations.self, from: JSONEncoder().encode(annotations))
        XCTAssertEqual(decoded, annotations)

        // A room summary written before walls carried positions.
        let old = #"{"walls":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","label":"Wall 1","width":3.6,"height":2.4}],"doors":[],"windows":[],"openings":[],"furniture":[],"floorArea":10.8}"#
        let room = try JSONDecoder().decode(RoomSummary.self, from: Data(old.utf8))
        XCTAssertEqual(room.walls.first?.width, 3.6)
        XCTAssertNil(room.walls.first?.start)
    }

    func testTypedSizesConvertToMetres() {
        XCTAssertEqual(LengthFormat.metres(fromInput: "200", imperial: false), 2)
        XCTAssertEqual(LengthFormat.metres(fromInput: " 62,5 ", imperial: false), 0.625)
        XCTAssertEqual(LengthFormat.metres(fromInput: "100", imperial: true)!, 2.54, accuracy: 1e-6)
        for bad in ["", "abc", "0", "-5", "1e9", "nan", "inf"] {
            XCTAssertNil(LengthFormat.metres(fromInput: bad, imperial: false), bad)
        }
        XCTAssertEqual(LengthFormat.inputText(2, imperial: false), "200")
        XCTAssertEqual(LengthFormat.inputText(0.625, imperial: false), "62.5")
        XCTAssertEqual(LengthFormat.metres(fromInput: LengthFormat.inputText(1.27, imperial: true), imperial: true)!, 1.27, accuracy: 1e-6)
    }

    func testKeyframeBudgetThinsInsteadOfStopping() {
        var budget = KeyframeBudget(limit: 8)
        var frames: [Int] = []
        for i in 0..<100 {
            frames.append(i)
            budget.trim(&frames)
            XCTAssertLessThan(frames.count, 8)
        }
        // Frames from the whole sweep survive, including the most recent ones.
        XCTAssertEqual(frames.first, 0)
        XCTAssertGreaterThan(frames.last!, 90)
        XCTAssertEqual(budget.minDistance, KeyframeBudget.maxDistance, "spacing widens but is capped")
        XCTAssertTrue(budget.wants(moved: budget.minDistance + 0.01, facingDot: 1))
        XCTAssertFalse(budget.wants(moved: 0.21, facingDot: 1))
        XCTAssertTrue(budget.wants(moved: 0, facingDot: 0.9))
    }
}

@MainActor
final class AnnotationStoreTests: XCTestCase {
    func testAnnotationsPersistPerCaptureAndDisappearWhenCleared() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AnnotationTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CaptureStore(root: root)
        let capture = try store.add(mesh: SampleFactory.sample(0).mesh, name: "Rock", kind: .sample)
        XCTAssertTrue(store.annotations(for: capture).isEmpty, "a capture with no sidecar has no annotations")

        var annotations = CaptureAnnotations()
        annotations.items.append(PlacedItem(name: "Crate", size: SIMD3(0.5, 0.5, 0.5), position: .zero))
        store.saveAnnotations(annotations, for: capture.id)
        XCTAssertEqual(CaptureStore(root: root).annotations(for: capture), annotations)

        store.saveAnnotations(CaptureAnnotations(), for: capture.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.layout.annotationsURL(for: capture.id).path))
        store.saveAnnotations(annotations, for: UUID()) // unknown capture: ignored, no stray folder
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0 != "index.json" }.count, 1)
    }
}

final class ScanSharpnessTests: XCTestCase {
    private func area(_ mesh: MeshData) -> Float {
        var total: Float = 0
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            let a = mesh.positions[Int(mesh.indices[t])], b = mesh.positions[Int(mesh.indices[t + 1])], c = mesh.positions[Int(mesh.indices[t + 2])]
            total += simd_length(simd_cross(b - a, c - a)) / 2
        }
        return total
    }

    /// How many triangles use each edge.
    private func edgeUse(_ mesh: MeshData) -> [UInt64: Int] {
        var use: [UInt64: Int] = [:]
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            for (a, b) in [(0, 1), (1, 2), (2, 0)] {
                let i = mesh.indices[t + a], j = mesh.indices[t + b]
                use[UInt64(min(i, j)) << 32 | UInt64(max(i, j)), default: 0] += 1
            }
        }
        return use
    }

    func testSubdividingAddsPointsWithoutChangingShape() throws {
        var quad = MeshData()
        quad.positions = [SIMD3(0, 0, 0), SIMD3(2, 0, 0), SIMD3(2, 0, 1), SIMD3(0, 0, 1)]
        quad.normals = Array(repeating: SIMD3(0, 1, 0), count: 4)
        quad.colors = Array(repeating: SIMD3(1, 0, 0), count: 4)
        quad.indices = [0, 2, 1, 0, 3, 2]

        let once = quad.subdivided()
        XCTAssertEqual(once.triangleCount, 8)
        XCTAssertEqual(once.vertexCount, 9, "the point on the shared edge is shared, not duplicated")
        XCTAssertEqual(once.bounds, quad.bounds)
        XCTAssertEqual(area(once), 2, accuracy: 1e-5)
        XCTAssertEqual(once.normals.count, 9)
        XCTAssertTrue(once.normals.allSatisfy { $0 == SIMD3(0, 1, 0) })
        XCTAssertTrue(once.colors.isEmpty, "old colours no longer match the points")
        XCTAssertTrue(once.positions.contains(SIMD3(1, 0, 0.5)), "the midpoint of the diagonal")

        // As many levels as the budget allows, and never more than two.
        XCTAssertEqual(quad.subdivided(maxTriangles: 1).triangleCount, 2)
        XCTAssertEqual(quad.subdivided(maxTriangles: 20).triangleCount, 8)
        XCTAssertEqual(quad.subdivided(maxTriangles: 32).triangleCount, 32)
        XCTAssertEqual(quad.subdivided(maxTriangles: 1_000_000).triangleCount, 32)

        // A closed surface stays closed: every edge is still shared by exactly two triangles.
        let boulder = SampleFactory.sample(0).mesh
        let fine = boulder.subdivided()
        XCTAssertEqual(fine.triangleCount, boulder.triangleCount * 4)
        XCTAssertEqual(Set(edgeUse(boulder).values), [2])
        XCTAssertEqual(Set(edgeUse(fine).values), [2])
        XCTAssertEqual(fine.bounds, boulder.bounds)
        XCTAssertEqual(area(fine), area(boulder), accuracy: area(boulder) * 1e-4)
    }

    func testTheBestViewDecidesAColourInsteadOfAnAverageOfAllViews() {
        func frame(at z: Float, pixel: (Int) -> UInt8) -> VertexColorizer.Keyframe {
            var rgba = [UInt8](repeating: 255, count: 100 * 100 * 4)
            for y in 0..<100 { for x in 0..<100 { for k in 0..<3 { rgba[(y * 100 + x) * 4 + k] = pixel(x) } } }
            var k = matrix_identity_float3x3
            k.columns.0.x = 100; k.columns.1.y = 100; k.columns.2.x = 50; k.columns.2.y = 50
            var pose = matrix_identity_float4x4
            pose.columns.3.z = z
            return VertexColorizer.Keyframe(width: 100, height: 100, rgba: rgba, intrinsics: k, cameraTransform: pose)
        }
        // A close, sharp view of a black/white edge, plus two views from further back that
        // are slightly off and so see only grey there.
        let sharp = frame(at: 0) { $0 < 50 ? 0 : 255 }
        let soft = [frame(at: 1) { _ in 128 }, frame(at: 1.2) { _ in 128 }]
        let positions = [SIMD3<Float>(-0.01, 0, -1), SIMD3<Float>(0.01, 0, -1)]
        let normals = [SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, 1)]
        let colors = VertexColorizer.colorize(positions: positions, normals: normals, keyframes: [sharp] + soft)
        XCTAssertLessThan(colors[0].x, 0.01, "one centimetre left of the edge is black, not grey")
        XCTAssertGreaterThan(colors[1].x, 0.99, "one centimetre right of it is white")
        // Order of the frames makes no difference.
        let reordered = VertexColorizer.colorize(positions: positions, normals: normals, keyframes: soft + [sharp])
        XCTAssertEqual(reordered[0].x, colors[0].x, accuracy: 1e-5)
        // Two equally good views still blend, so there is no hard seam between them.
        let twins = VertexColorizer.colorize(positions: [SIMD3(0.2, 0, -1)], normals: [SIMD3(0, 0, 1)],
                                             keyframes: [frame(at: 0) { _ in 0 }, frame(at: 0) { _ in 255 }])
        XCTAssertEqual(twins[0].x, 0.5, accuracy: 0.01)
    }

    func testAFinishedScanGetsFinerColourWithinItsBudget() throws {
        let boulder = SampleFactory.sample(0).mesh
        var plain = boulder
        plain.colors = []
        var k = matrix_identity_float3x3
        k.columns.0.x = 100; k.columns.1.y = 100; k.columns.2.x = 50; k.columns.2.y = 50
        var pose = matrix_identity_float4x4
        pose.columns.3 = SIMD4(0, 0.3, 2, 1)
        let keyframe = VertexColorizer.Keyframe(width: 100, height: 100, rgba: [UInt8](repeating: 200, count: 40_000),
                                                intrinsics: k, cameraTransform: pose)

        let coloured = LiDARScanController.finalize(ScanSnapshot(mesh: plain, keyframes: [keyframe], frames: [])).mesh
        XCTAssertGreaterThan(coloured.triangleCount, boulder.triangleCount, "points were added for finer colour")
        XCTAssertLessThanOrEqual(coloured.triangleCount, LiDARScanController.colourTriangleBudget)
        XCTAssertEqual(coloured.colors.count, coloured.vertexCount)
        let size = try XCTUnwrap(coloured.bounds).size, original = try XCTUnwrap(boulder.bounds).size
        XCTAssertEqual(simd_distance(size, original), 0, accuracy: 1e-4, "the scan keeps its true size")

        // With no colour frames there is nothing to gain from extra points.
        XCTAssertEqual(LiDARScanController.finalize(ScanSnapshot(mesh: plain, keyframes: [], frames: [])).mesh.triangleCount, boulder.triangleCount)
    }

    func testPreviewModelMatchesTheMeshAndIsUncoloured() throws {
        XCTAssertNil(ScanPreview.make(from: MeshData(), version: 1))
        let room = SampleFactory.sample(2).mesh
        let preview = try XCTUnwrap(ScanPreview.make(from: room, version: 7))
        XCTAssertEqual(preview.version, 7)
        XCTAssertEqual(preview.triangleCount, room.triangleCount)
        XCTAssertEqual(preview.bounds, room.bounds)
        XCTAssertTrue(preview.geometry.sources(for: .color).isEmpty, "colour is added when the scan is finished")
        let (lo, hi) = preview.geometry.boundingBox
        XCTAssertEqual(hi.x - lo.x, try XCTUnwrap(room.bounds).size.x, accuracy: 1e-4)
        XCTAssertEqual(preview.geometry.firstMaterial?.isDoubleSided, false)
    }
}

final class CameraRigTests: XCTestCase {
    private func assertClose(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(simd_distance(a, b), 0, accuracy: 1e-4, message, line: line)
    }

    func testHomeMatchesTheStagedCameraSoResetRestoresTheThumbnailFraming() throws {
        let scene = SceneStage.makeScene(content: SampleFactory.sample(2).mesh.makeNode())
        let camera = try XCTUnwrap(SceneStage.cameraNode(in: scene))
        let content = try XCTUnwrap(SceneStage.contentNode(in: scene))
        let center = SceneStage.boundingSphere(of: content).center
        let rig = CameraRig(transform: camera.simdWorldTransform, pivotDistance: simd_distance(camera.simdWorldPosition, center))
        let original = camera.simdWorldTransform, rebuilt = rig.transform
        for column in 0..<4 {
            XCTAssertEqual(simd_distance(original[column], rebuilt[column]), 0, accuracy: 1e-4, "column \(column)")
        }
        assertClose(rig.pivot, center, "the camera starts out turning about the model's centre")

        // Wander off, then reset: exactly the same view again.
        var moved = rig
        moved.turn(yaw: 1.1, pitch: -0.4)
        moved.advance(3, closest: 0.1)
        moved.slide(right: 0.7, up: -0.2)
        XCTAssertNotEqual(moved, rig)
        moved = rig
        XCTAssertEqual(moved.transform, rig.transform)
    }

    func testTurningKeepsThePivotAndLookingKeepsTheEye() {
        var rig = CameraRig(eye: SIMD3(0, 1, 4), lookingAt: SIMD3(0, 1, 0))
        XCTAssertEqual(rig.pivotDistance, 4, accuracy: 1e-5)
        assertClose(rig.forward, SIMD3(0, 0, -1))
        assertClose(rig.right, SIMD3(1, 0, 0))
        assertClose(rig.up, SIMD3(0, 1, 0))

        rig.turn(yaw: .pi / 2, pitch: 0)
        assertClose(rig.pivot, SIMD3(0, 1, 0), "the point being looked at does not move")
        assertClose(rig.eye, SIMD3(4, 1, 0), "the camera swung a quarter turn around it")
        XCTAssertEqual(rig.up.y, 1, accuracy: 1e-5, "the horizon stays level")

        let eye = rig.eye
        rig.look(yaw: 0.6, pitch: 0.3)
        assertClose(rig.eye, eye, "looking around does not move the camera")
        XCTAssertGreaterThan(simd_distance(rig.pivot, SIMD3(0, 1, 0)), 0.5, "but it now faces somewhere else")

        // Tilt stops short of straight up or down, however far the finger goes.
        rig.turn(yaw: 0, pitch: 10)
        XCTAssertEqual(rig.pitch, CameraRig.maxPitch)
        rig.look(yaw: 0, pitch: -10)
        XCTAssertEqual(rig.pitch, -CameraRig.maxPitch)
        XCTAssertGreaterThan(simd_length(rig.right), 0.99)
    }

    func testMovingForwardCarriesOnThroughThePivot() {
        var rig = CameraRig(eye: SIMD3(0, 0, 4), lookingAt: .zero)
        rig.advance(3, closest: 0.2)
        assertClose(rig.eye, SIMD3(0, 0, 1))
        assertClose(rig.pivot, .zero, "approaching: the pivot holds still")
        rig.advance(3, closest: 0.2)
        assertClose(rig.eye, SIMD3(0, 0, -2), "the camera went straight through where the pivot was")
        XCTAssertEqual(rig.pivotDistance, 0.2, accuracy: 1e-5)
        assertClose(rig.pivot, SIMD3(0, 0, -2.2), "and the pivot is now just ahead of it")
        rig.advance(-1, closest: 0.2)
        assertClose(rig.eye, SIMD3(0, 0, -1), "backing away works the same in reverse")

        rig.slide(right: 2, up: 1)
        assertClose(rig.eye, SIMD3(2, 1, -1))
        assertClose(rig.forward, SIMD3(0, 0, -1), "sliding does not turn the camera")
    }

    func testAimingAtASpotMakesItThePivotAndTheCameraCannotGetLost() {
        var rig = CameraRig(eye: SIMD3(0, 1, 4), lookingAt: .zero)
        rig.aim(at: SIMD3(3, 1, 4))
        assertClose(rig.pivot, SIMD3(3, 1, 4))
        assertClose(rig.eye, SIMD3(0, 1, 4))
        assertClose(rig.forward, SIMD3(1, 0, 0))

        rig.advance(-500, closest: 0.1)
        rig.confine(to: .zero, limit: 20)
        XCTAssertEqual(simd_length(rig.eye), 20, accuracy: 1e-3)
        let near = CameraRig(eye: SIMD3(1, 1, 1), lookingAt: .zero)
        var kept = near
        kept.confine(to: .zero, limit: 20)
        XCTAssertEqual(kept, near, "inside the limit nothing changes")
    }
}
