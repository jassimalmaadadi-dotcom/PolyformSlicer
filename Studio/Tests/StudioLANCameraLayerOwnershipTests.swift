import XCTest
import AVFoundation
import UIKit
@testable import Studio

/// Only UIKit/display-layer ownership; these tests never open a camera connection.
@MainActor final class StudioLANCameraLayerOwnershipTests: XCTestCase {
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
