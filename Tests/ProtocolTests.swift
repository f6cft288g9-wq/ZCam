import XCTest

final class ProtocolTests: XCTestCase {

    func testRoundTripSingleMessage() throws {
        let payload = Data((0..<1000).map { UInt8($0 % 251) })
        let packet = WireCodec.encode(.videoFrame, flags: WireFlags.keyframe, payload: payload)
        let decoder = WireDecoder()
        let messages = try decoder.append(packet)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].type, .videoFrame)
        XCTAssertEqual(messages[0].flags, WireFlags.keyframe)
        XCTAssertEqual(messages[0].payload, payload)
        XCTAssertEqual(decoder.bufferedBytes, 0)
    }

    func testByteByByteDelivery() throws {
        let a = WireCodec.encode(.heartbeat)
        let b = WireCodec.encode(.status, payload: Data("hello".utf8))
        let stream = a + b
        let decoder = WireDecoder()
        var received: [WireMessage] = []
        for byte in stream {
            received += try decoder.append(Data([byte]))
        }
        XCTAssertEqual(received.map(\.type), [.heartbeat, .status])
        XCTAssertEqual(received[1].payload, Data("hello".utf8))
    }

    func testManyMessagesInOneChunkAndRandomSplits() throws {
        var stream = Data()
        var expected: [Data] = []
        for i in 0..<300 {
            let p = Data(repeating: UInt8(i % 255), count: (i * 977) % 40_000)
            expected.append(p)
            stream += WireCodec.encode(.audioFrame, payload: p)
        }
        let decoder = WireDecoder()
        var got: [Data] = []
        var offset = 0
        var rng = SystemRandomNumberGenerator()
        while offset < stream.count {
            let n = min(stream.count - offset, Int.random(in: 1...70_000, using: &rng))
            got += try decoder.append(stream.subdata(in: offset..<(offset + n))).map(\.payload)
            offset += n
        }
        XCTAssertEqual(got, expected)
    }

    func testBadMagicThrows() {
        var packet = WireCodec.encode(.hello, payload: Data("x".utf8))
        packet[0] = 0x00
        XCTAssertThrowsError(try WireDecoder().append(packet))
    }

    func testOversizedPayloadThrows() {
        var w = ByteWriter()
        w.u32(ZCamConst.magic)
        w.u16(ZCamConst.wireVersion)
        w.u8(MsgType.videoFrame.rawValue)
        w.u8(0)
        w.u32(UInt32(ZCamConst.maxPayload + 1))
        w.u32(0)
        XCTAssertThrowsError(try WireDecoder().append(w.data))
    }

    func testUnknownTypeIsSkipped() throws {
        var w = ByteWriter()
        w.u32(ZCamConst.magic)
        w.u16(ZCamConst.wireVersion)
        w.u8(200)
        w.u8(0)
        w.u32(3)
        w.u32(0)
        w.bytes(Data([1, 2, 3]))
        let stream = w.data + WireCodec.encode(.heartbeat)
        let messages = try WireDecoder().append(stream)
        XCTAssertEqual(messages.map(\.type), [.heartbeat])
    }

    func testVideoFormatRoundTrip() throws {
        let f = VideoFormatPayload(width: 3840, height: 2160, fps: 30, parameterSets: [Data([0x40, 1, 2]), Data([0x42, 3, 4, 5]), Data([0x44, 6])])
        let decoded = try VideoFormatPayload.decode(f.encoded())
        XCTAssertEqual(decoded, f)
    }

    func testVideoFrameRoundTrip() throws {
        let f = VideoFramePayload(ptsNanos: 123_456_789_012, frameIndex: 42, data: Data(repeating: 7, count: 5000))
        let d = try VideoFramePayload.decode(f.encoded())
        XCTAssertEqual(d.ptsNanos, f.ptsNanos)
        XCTAssertEqual(d.frameIndex, 42)
        XCTAssertEqual(d.data, f.data)
    }

    func testAudioFrameValidation() throws {
        let good = AudioFramePayload(ptsNanos: 1, sampleRate: 48000, channels: 2, frameCount: 10, pcm: Data(count: 40))
        XCTAssertNoThrow(try AudioFramePayload.decode(good.encoded()))
        let bad = AudioFramePayload(ptsNanos: 1, sampleRate: 48000, channels: 2, frameCount: 10, pcm: Data(count: 39))
        XCTAssertThrowsError(try AudioFramePayload.decode(bad.encoded()))
    }

    func testTruncatedPayloadsDoNotCrash() {
        XCTAssertThrowsError(try VideoFormatPayload.decode(Data([1, 2, 3])))
        XCTAssertThrowsError(try VideoFramePayload.decode(Data([1, 2])))
        XCTAssertThrowsError(try AudioFramePayload.decode(Data()))
    }

    func testCommandJSONRoundTrip() throws {
        var cfg = CaptureConfig()
        cfg.preset = .uhd60
        cfg.rotation = .portrait
        let commands: [CameraCommand] = [
            .startStream(config: cfg), .stopStream, .forceKeyframe, .updateBitrate(mbps: 66),
            .setZoom(factor: 0.5, smooth: true), .setAutoMacro(enabled: false), .focusAt(x: 0.25, y: 0.75),
            .setFocusMode(mode: .locked), .setLensPosition(position: 0.3), .setExposureMode(mode: .antiFlicker50),
            .setExposureBias(ev: -0.7), .setWhiteBalance(mode: .locked), .setTorch(level: 0.5),
            .setRecordingIndicator(recording: true),
        ]
        for (i, c) in commands.enumerated() {
            let data = JSONIO.encode(CommandEnvelope(id: UInt32(i), command: c))
            let back = try JSONIO.decode(CommandEnvelope.self, from: data)
            XCTAssertEqual(back.id, UInt32(i))
            XCTAssertEqual(String(describing: back.command), String(describing: c))
        }
    }

    func testStatusJSONRoundTrip() throws {
        var s = DeviceStatus()
        s.batteryLevel = 0.8
        s.config = CaptureConfig()
        s.lensStops = [0.5, 1, 2, 5]
        s.interruption = "来电"
        let back = try JSONIO.decode(DeviceStatus.self, from: JSONIO.encode(s))
        XCTAssertEqual(back, s)
    }

    func testConfigOutputDimensions() {
        var c = CaptureConfig()
        c.preset = .uhd30
        c.rotation = .portrait
        XCTAssertEqual(c.outputWidth, 2160)
        XCTAssertEqual(c.outputHeight, 3840)
        var d = c
        d.bitrateMbps = 70
        XCTAssertFalse(c.requiresRestart(comparedTo: d))
        d.rotation = .landscape
        XCTAssertTrue(c.requiresRestart(comparedTo: d))
    }

    func testFormatting() {
        XCTAssertEqual(Fmt.shutter(0.01), "1/100")
        XCTAssertEqual(Fmt.shutter(0.02), "1/50")
        XCTAssertEqual(Fmt.zoom(0.5), "0.5×")
        XCTAssertEqual(Fmt.zoom(5), "5×")
        XCTAssertEqual(Fmt.duration(3725), "01:02:05")
    }
}
