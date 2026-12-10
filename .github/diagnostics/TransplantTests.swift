// Copied into Meta's CameraAccess sample by the mock-diagnostics workflow (never built in our app).
// Our minimal mock-glasses steps, run inside Meta's project: if these pass there, the difference is
// our project's build; if they fail, it's our test steps.
@testable import CameraAccess
import Foundation
import UIKit
import MWDATCore
import MWDATMockDevice
import XCTest

@MainActor
final class TransplantTests: XCTestCase {
    override func tearDown() async throws {
        await MockDeviceKit.shared.disable()
        try await super.tearDown()
    }

    private func pairDonned(capturedImage: Bool) async throws -> MockGlasses {
        try? Wearables.configure()
        MockDeviceKit.shared.enable()
        let device = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
        device.powerOn()
        device.don()
        if capturedImage {
            let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mock-photo.png")
            try png.write(to: url)
            device.services.camera.setCapturedImage(fileURL: url)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        return device
    }

    private func waitForActiveDevice() async -> DeviceIdentifier? {
        // Listen as Meta's CameraViewModel does, and poll so a stream that ignores cancel can't hang us.
        let selector = AutoDeviceSelector(wearables: Wearables.shared)
        let listening = Task { for await _ in selector.activeDeviceStream() {} }
        defer { listening.cancel() }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let id = selector.activeDevice { return id }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private func snapshot() -> String {
        Wearables.shared.devices.map { id in
            "\(id):\(Wearables.shared.deviceForIdentifier(id).map { "\($0.linkState)" } ?? "gone")"
        }.description
    }

    func testOurStepsGetAnActiveDevice() async throws {
        _ = try await pairDonned(capturedImage: true)
        let id = await waitForActiveDevice()
        XCTAssertNotNil(id, "no active device; devices=\(snapshot())")
    }

    func testOurStepsWithoutCapturedImage() async throws {
        _ = try await pairDonned(capturedImage: false)
        let id = await waitForActiveDevice()
        XCTAssertNotNil(id, "no active device; devices=\(snapshot())")
    }

    /// Prints what the SDK can see about the host app, for diffing Meta's host against ours.
    func testHostStateDump() {
        let app = UIApplication.shared
        let scenes = app.connectedScenes.map { "\(type(of: $0)):\($0.activationState.rawValue)" }
        let keys = Bundle.main.infoDictionary?.keys.sorted() ?? []
        print("HOSTSTATE bundle=\(Bundle.main.bundleIdentifier ?? "nil") appState=\(app.applicationState.rawValue) scenes=\(scenes) keys=\(keys)")
    }
}
