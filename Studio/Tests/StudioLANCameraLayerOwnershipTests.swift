import XCTest
import AVFoundation
import UIKit
import SwiftUI
@testable import Studio

/// Only UIKit/display-layer ownership; these tests never open a camera connection.
@MainActor final class StudioLANCameraLayerOwnershipTests: XCTestCase {
    func testInlineHostStaysVisibleWhileConnectingAndLive() throws {
        let video = AVSampleBufferDisplayLayer()
        func tile(live: Bool) -> some View {
            StudioCameraHero(live: live, connecting: !live, stopping: false, unavailable: false,
                             message: nil, imageIdentifier: "device.camera.image", play: {}, stop: {}) {
                StudioSampleLayerView(layer: video)
            }
            .frame(width: 480, height: 270)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first(where: \.isKeyWindow), window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: tile(live: false))
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        controller.view.layoutIfNeeded()
        let inline = try XCTUnwrap(video.superlayer?.delegate as? StudioSampleLayerView.Host)
        for live in [false, true] {
            if live { controller.rootView = tile(live: true); controller.view.layoutIfNeeded() }
            XCTAssertTrue(inline.window === window)
            XCTAssertTrue(video.superlayer === inline.layer, "Joining and live must use the same host")
            XCTAssertEqual(video.frame, inline.bounds)
            XCTAssertGreaterThan(inline.bounds.height, 0)
            var layer: CALayer? = inline.layer
            while let current = layer {
                XCTAssertFalse(current.isHidden, "The video host must stay mounted behind the placeholder")
                XCTAssertEqual(current.opacity, 1, "Mask the placeholder in SwiftUI without hiding the video host")
                layer = current.superlayer
            }
        }
    }

    private func inlineWindow() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        return UIWindow(windowScene: scene)
    }

    func testInlineReplacementWaitsForAWindowAndNonEmptyBounds() throws {
        let window = try inlineWindow()
        let video = AVSampleBufferDisplayLayer()
        let mounted = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 480, height: 270))
        let incoming = StudioSampleLayerView.Host()
        window.addSubview(mounted)
        mounted.attachVideo(video)
        incoming.attachVideo(video)
        XCTAssertTrue(video.superlayer === mounted.layer)
        window.addSubview(incoming)
        incoming.layoutIfNeeded()
        XCTAssertTrue(video.superlayer === mounted.layer, "Measuring an empty tile must not take the picture")
        incoming.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        incoming.layoutIfNeeded()
        XCTAssertTrue(video.superlayer === incoming.layer)
        XCTAssertEqual(video.frame, incoming.bounds)
        mounted.detachVideo()
        XCTAssertTrue(video.superlayer === incoming.layer)
    }

    func testDelayedLayoutCannotStealFromANewerInlineHost() throws {
        try checkDelayedLayout(fullScreen: false)
    }

    func testDelayedLayoutCannotStealTheNewerFullScreenReturnHost() throws {
        try checkDelayedLayout(fullScreen: true)
    }

    func testDelayedLayoutCannotStealFromANewerOffscreenHost() throws {
        try checkDelayedLayout(fullScreen: false, removeCurrent: true)
    }

    private func checkDelayedLayout(fullScreen: Bool, removeCurrent: Bool = false) throws {
        let window = try inlineWindow()
        let video = AVSampleBufferDisplayLayer()
        let frame = CGRect(x: 0, y: 0, width: 480, height: 270)
        let original = StudioSampleLayerView.Host(frame: frame), pending = StudioSampleLayerView.Host()
        let current = StudioSampleLayerView.Host(frame: frame), viewer = StudioSampleLayerView.Host(frame: frame)
        window.addSubview(original)
        original.attachVideo(video)
        if fullScreen { viewer.attachVideo(video, fullScreen: true) }
        window.addSubview(pending)
        pending.attachVideo(video)
        window.addSubview(current)
        current.attachVideo(video)
        original.detachVideo()
        if removeCurrent { current.removeFromSuperview() }
        pending.frame = frame
        pending.layoutIfNeeded()
        pending.attachVideo(video) // A second late callback must not get a new place in the order.
        pending.detachVideo()
        if fullScreen {
            XCTAssertTrue(video.superlayer === viewer.layer)
            viewer.detachVideo()
        }
        XCTAssertTrue(video.superlayer === current.layer)
        XCTAssertEqual(video.frame, current.bounds)
    }

    func testChangingSourceCancelsDeferredInlineHandoff() throws {
        let window = try inlineWindow()
        let old = AVSampleBufferDisplayLayer(), replacement = AVSampleBufferDisplayLayer()
        let original = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 480, height: 270))
        let pending = StudioSampleLayerView.Host(), viewer = StudioSampleLayerView.Host()
        window.addSubview(original)
        original.attachVideo(old)
        viewer.attachVideo(old, fullScreen: true)
        pending.attachVideo(old)
        pending.attachVideo(replacement)
        original.detachVideo()
        window.addSubview(pending)
        pending.frame = original.frame
        pending.layoutIfNeeded()
        viewer.detachVideo()
        XCTAssertNil(old.superlayer)
        XCTAssertTrue(replacement.superlayer === pending.layer)
        XCTAssertEqual(replacement.frame, pending.bounds)
    }

    func testLateInlineUpdateDoesNotStealLayerBackFromReplacement() {
        let video = AVSampleBufferDisplayLayer()
        let old = StudioSampleLayerView.Host(), current = StudioSampleLayerView.Host()
        old.attachVideo(video)
        current.attachVideo(video)
        old.attachVideo(video) // A final update can arrive before SwiftUI dismantles the outgoing host.
        old.detachVideo()
        XCTAssertTrue(video.superlayer === current.layer)
    }

    func testLateInlineUpdateDoesNotReplaceFullScreenReturnDestination() {
        let video = AVSampleBufferDisplayLayer()
        let old = StudioSampleLayerView.Host(), current = StudioSampleLayerView.Host()
        let viewer = StudioSampleLayerView.Host()
        old.attachVideo(video)
        viewer.attachVideo(video, fullScreen: true)
        current.attachVideo(video)
        old.attachVideo(video)
        old.detachVideo()
        XCTAssertTrue(video.superlayer === viewer.layer)
        viewer.detachVideo()
        XCTAssertTrue(video.superlayer === current.layer)
    }

    func testSameIdentityReattachesAfterLayerWasDetached() {
        let video = AVSampleBufferDisplayLayer(), inline = StudioSampleLayerView.Host()
        inline.attachVideo(video)
        video.removeFromSuperlayer()
        XCTAssertTrue(inline.video === video)
        inline.attachVideo(video)
        XCTAssertTrue(video.superlayer === inline.layer, "Actual superlayer ownership wins over stored identity")
    }

    func testSameLayerReturnsFromFullScreenToInline() {
        let video = AVSampleBufferDisplayLayer()
        let inline = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let fullscreen = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        inline.attachVideo(video)
        XCTAssertTrue(video.superlayer === inline.layer)
        fullscreen.attachVideo(video, fullScreen: true)
        XCTAssertTrue(video.superlayer === fullscreen.layer)
        XCTAssertTrue(inline.video === video, "The inline host retains its desired layer identity")
        fullscreen.detachVideo()
        XCTAssertTrue(video.superlayer === inline.layer, "Dismiss restores the existing inline host without a new frame or connection")
        XCTAssertEqual(video.frame, inline.bounds)
        inline.attachVideo(video)
        XCTAssertTrue(video.superlayer === inline.layer)
    }

    /// The printer's picture is narrower than the tile (owner, 13 Nov 2026: black bars left and
    /// right of the live feed): the tile fills its frame, full screen shows the whole picture.
    func testTheTileFillsItsFrameAndFullScreenShowsTheWholePicture() {
        let video = AVSampleBufferDisplayLayer()
        let inline = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let fullscreen = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        inline.attachVideo(video)
        XCTAssertEqual(video.videoGravity, .resizeAspectFill)
        fullscreen.attachVideo(video, fullScreen: true)
        XCTAssertEqual(video.videoGravity, .resizeAspect)
        inline.attachVideo(video)
        XCTAssertEqual(video.videoGravity, .resizeAspect, "A redraw of the tile does not change the full-screen picture")
        fullscreen.detachVideo()
        XCTAssertEqual(video.videoGravity, .resizeAspectFill, "Back in the tile, it fills again")
    }

    func testInlineRedrawAndLayoutCannotStealOrResizeFullScreenLayer() {
        let video = AVSampleBufferDisplayLayer()
        let inline = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        let fullscreen = StudioSampleLayerView.Host(frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        inline.attachVideo(video); fullscreen.attachVideo(video, fullScreen: true)
        inline.attachVideo(video)
        inline.bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        inline.layoutSubviews()
        XCTAssertTrue(video.superlayer === fullscreen.layer)
        XCTAssertEqual(video.frame, fullscreen.bounds)
        fullscreen.detachVideo()
        XCTAssertTrue(video.superlayer === inline.layer)
        XCTAssertEqual(video.frame, inline.bounds)
    }

    func testLateInlineCleanupDoesNotDetachFullScreenOrResurrectDeadHost() {
        let video = AVSampleBufferDisplayLayer()
        let inline = StudioSampleLayerView.Host(), fullscreen = StudioSampleLayerView.Host()
        inline.attachVideo(video); fullscreen.attachVideo(video, fullScreen: true)
        inline.detachVideo()
        XCTAssertTrue(video.superlayer === fullscreen.layer)
        XCTAssertNil(inline.video)
        fullscreen.detachVideo()
        XCTAssertNil(video.superlayer, "A dismantled inline host must not be restored")
    }

    func testNewInlineHostBecomesReturnDestinationWithoutStealingPicture() {
        let video = AVSampleBufferDisplayLayer()
        let oldInline = StudioSampleLayerView.Host(), newInline = StudioSampleLayerView.Host()
        let fullscreen = StudioSampleLayerView.Host()
        oldInline.attachVideo(video); fullscreen.attachVideo(video, fullScreen: true)
        newInline.attachVideo(video); oldInline.detachVideo()
        XCTAssertTrue(video.superlayer === fullscreen.layer)
        fullscreen.detachVideo()
        XCTAssertTrue(video.superlayer === newInline.layer)
        fullscreen.detachVideo()
        XCTAssertTrue(video.superlayer === newInline.layer, "Repeated late cleanup cannot remove the restored picture")
    }

    func testLateFullScreenCleanupCannotRemoveNewOwnersLayer() {
        let video = AVSampleBufferDisplayLayer()
        let inline = StudioSampleLayerView.Host(), oldFull = StudioSampleLayerView.Host(), newFull = StudioSampleLayerView.Host()
        inline.attachVideo(video); oldFull.attachVideo(video, fullScreen: true); newFull.attachVideo(video, fullScreen: true)
        oldFull.detachVideo()
        XCTAssertTrue(video.superlayer === newFull.layer)
        newFull.detachVideo()
        XCTAssertTrue(video.superlayer === inline.layer)
    }

    func testChangingInlineSourceDoesNotRemoveOrRestoreOldFullScreenSource() {
        let oldVideo = AVSampleBufferDisplayLayer(), newVideo = AVSampleBufferDisplayLayer()
        let inline = StudioSampleLayerView.Host(), fullscreen = StudioSampleLayerView.Host()
        inline.attachVideo(oldVideo); fullscreen.attachVideo(oldVideo, fullScreen: true)
        inline.attachVideo(newVideo)
        XCTAssertTrue(oldVideo.superlayer === fullscreen.layer)
        XCTAssertTrue(newVideo.superlayer === inline.layer)
        fullscreen.detachVideo()
        XCTAssertNil(oldVideo.superlayer)
        XCTAssertTrue(newVideo.superlayer === inline.layer)
    }
}
