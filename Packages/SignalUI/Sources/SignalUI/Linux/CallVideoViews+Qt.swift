#if os(Linux)
@_spi(Qt) import SwiftUI

public struct RemoteVideoView: View {
    let source: (any CallVideoFrameSource)?
    let fit: VideoRenderer.Fit
    let maxWidth, maxHeight: Int
    let onSize: ((Int, Int) -> Void)?
    @State private var surface = QtLiveRasterSource()

    public init(source: (any CallVideoFrameSource)?, fit: VideoRenderer.Fit = .cover, maxWidth: Int = CallVideoConstants.maxFrame.width,
                maxHeight: Int = CallVideoConstants.maxFrame.height, onSize: ((Int, Int) -> Void)? = nil) {
        self.source = source
        self.fit = fit
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.onSize = onSize
    }

    private struct Feed: Equatable {
        let source: ObjectIdentifier?
        let width, height: Int
    }

    public var body: some View {
        QtLiveRasterView(source: surface, fit: fit == .cover ? .cover : .contain)
        .task(id: Feed(source: source.map(ObjectIdentifier.init), width: maxWidth, height: maxHeight)) {
            surface.clear()
            guard let source, (1...CallVideoConstants.maxFrame.width).contains(maxWidth),
                  (1...CallVideoConstants.maxFrame.height).contains(maxHeight) else { return }
            var buffer = [UInt8](repeating: 0, count: maxWidth * maxHeight * 4)
            var previous: CGSize?
            while !Task.isCancelled {
                if let size = source.receiveVideoFrame(into: &buffer, maxWidth: maxWidth, maxHeight: maxHeight),
                   (1...maxWidth).contains(size.width), (1...maxHeight).contains(size.height),
                   size.width * size.height * 4 <= buffer.count {
                    surface.present(rgba8: Data(buffer.prefix(size.width * size.height * 4)), width: size.width, height: size.height)
                    let measured = CGSize(width: size.width, height: size.height)
                    if measured != previous {
                        previous = measured
                        onSize?(size.width, size.height)
                    }
                }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { break }
            }
            surface.clear()
        }
    }
}

@MainActor public final class LocalVideoModel {
    public private(set) var current: VideoPlanes?
    let surface = QtLiveRasterSource()
    private var pending: CapturedFrame?
    private var worker: Task<Void, Never>?
    private var generation: UInt64 = 0
    public init() {}

    /// Coalesces to the latest frame, converts NV12 → RGBA off the main thread, and pushes
    /// directly to the Qt RasterWidget without triggering SwiftUI layout or material blur.
    public func present(_ frame: CapturedFrame) {
        pending = frame
        guard worker == nil else { return }
        let gen = generation
        worker = Task { [weak self] in
            while let self, !Task.isCancelled, self.generation == gen, let next = self.pending {
                self.pending = nil
                let rendered = await Task.detached(priority: .userInitiated) {
                    VideoRenderer.nv12Image(width: next.width, height: next.height, nv12: next.nv12, mirrored: true, bgra: true)
                }.value
                guard self.generation == gen else { break }
                if let rendered {
                    self.surface.present(bgra8: rendered.pixels, width: rendered.width, height: rendered.height)
                }
            }
            if let self, self.generation == gen { self.worker = nil }
        }
    }

    public func clear() {
        generation &+= 1
        pending = nil
        worker?.cancel()
        worker = nil
        current = nil
        surface.clear()
    }
}

public struct LocalVideoView: View {
    let model: LocalVideoModel
    let fit: VideoRenderer.Fit
    public init(model: LocalVideoModel, fit: VideoRenderer.Fit = .cover) {
        self.model = model
        self.fit = fit
    }
    public var body: some View {
        QtLiveRasterView(source: model.surface, fit: fit == .cover ? .cover : .contain)
    }
}
#endif
