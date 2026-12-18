import CoreGraphics

public struct RemoteDisplaySize: Sendable, Equatable {
    /// Apple's compound screen codec can advertise an 8192-pixel virtual
    /// display, but the public VideoToolbox path rejects full-width bands above
    /// 5120 pixels asynchronously with kVTVideoDecoderBadDataErr. Keep Match
    /// Client inside the largest coded dimension this receiver can sustain.
    private static let maximumDecodedPixelDimension: CGFloat = 5120

    /// The negotiated screen profile uses a 60 fps tier through 3840×2160 and
    /// a 30 fps tier for larger areas such as 3840×2304 and 3696×2416. A Match
    /// Client window larger than UHD must therefore trade
    /// a few percent of backing resolution for the full 60 fps.
    private static let maximumSustained60FPSPixelArea: CGFloat = 3840 * 2160

    public let pixelWidth: UInt16
    public let pixelHeight: UInt16
    public let pointWidth: UInt16
    public let pointHeight: UInt16

    /// Phone clients expand small viewports to a 1024×600-point workspace.
    /// Tablet windows can request their native point size. Both paths preserve
    /// the aspect ratio. Constrained video can also use 1× for small workspaces.
    public static func matching(viewSize: CGSize, expandsSmallWorkspaces: Bool = true,
                                constrainedFramebuffer: Bool = false, videoPixelLimit: Int? = nil) -> RemoteDisplaySize? {
        guard viewSize.width.isFinite,
              viewSize.height.isFinite,
              viewSize.width >= 1,
              viewSize.height >= 1 else { return nil }

        // Bound the existing Retina target, including its small-workspace
        // policy. At phone sizes a 2× fit would leave less than 600 points
        // on the short axis. Use 1× there, without exceeding the Retina fit.
        if let videoPixelLimit, !constrainedFramebuffer {
            guard let full = matching(viewSize: viewSize, expandsSmallWorkspaces: expandsSmallWorkspaces),
                  videoPixelLimit > 0 else { return nil }
            let w = CGFloat(full.pixelWidth), h = CGFloat(full.pixelHeight)
            let fit = min(1, sqrt(CGFloat(videoPixelLimit) / (w * h)))
            let width = UInt16(w * fit / 16) * 16
            let height = UInt16(h * fit / 16) * 16
            guard width > 0, height > 0 else { return nil }
            let density: UInt16 = width >= 2048 && height >= 1200 ? 2 : 1
            return Self(pixelWidth: width, pixelHeight: height,
                        pointWidth: width / density, pointHeight: height / density)
        }
        let uiScale = constrainedFramebuffer ? 1 : 2
        let workspaceScale = expandsSmallWorkspaces ? max(
            1,
            1024 / viewSize.width,
            600 / viewSize.height) : 1
        var pointWidthValue = viewSize.width * workspaceScale
        var pointHeightValue = viewSize.height * workspaceScale

        // Each HEVC band is full desktop width. Fit both axes together so a
        // large or unusually shaped window cannot negotiate a coded dimension
        // that creates a valid VT session but then fails every submitted frame.
        let maximumDecodedPointDimension = maximumDecodedPixelDimension
            / CGFloat(uiScale)
        let decodeFit = min(
            1,
            maximumDecodedPointDimension / pointWidthValue,
            maximumDecodedPointDimension / pointHeightValue)
        pointWidthValue *= decodeFit
        pointHeightValue *= decodeFit

        // Stay inside the encoder's 60 fps area tier (see
        // maximumSustained60FPSPixelArea): shrink both axes uniformly so the
        // negotiated pixel area never crosses into the server's 30 fps mode.
        let maximumPointArea: CGFloat = constrainedFramebuffer ? 1_500_000 : maximumSustained60FPSPixelArea
            / CGFloat(uiScale * uiScale)
        let fpsFit = min(
            1,
            (maximumPointArea / (pointWidthValue * pointHeightValue))
                .squareRoot())
        pointWidthValue *= fpsFit
        pointHeightValue *= fpsFit

        // Apple's compound HEVC encoder requires each full-width band on a
        // 16-pixel codec boundary. Quantize in point space so Match Client can
        // accept arbitrary window shapes while preserving an exact 2× backing
        // ratio (8 points × 2 = 16 pixels) instead of silently falling to 1×.
        let pointAlignment: CGFloat = 8
        // When the fps cap engaged, alignment must not round back up across
        // the area threshold it just enforced.
        let nearestWidth = (pointWidthValue / pointAlignment).rounded() * pointAlignment
        let nearestHeight = (pointHeightValue / pointAlignment).rounded() * pointAlignment
        let alignmentRounding: FloatingPointRoundingRule =
            fpsFit < 1 || nearestWidth * nearestHeight > maximumPointArea ? .down : .toNearestOrAwayFromZero
        let roundedPointWidth = (pointWidthValue / pointAlignment)
            .rounded(alignmentRounding) * pointAlignment
        let roundedPointHeight = (pointHeightValue / pointAlignment)
            .rounded(alignmentRounding) * pointAlignment
        let maximumPointDimension = min(
            CGFloat(Int(UInt16.max) / uiScale),
            maximumDecodedPointDimension)
        guard roundedPointWidth <= maximumPointDimension,
              roundedPointHeight <= maximumPointDimension else { return nil }

        let pointWidth = max(1, Int(roundedPointWidth))
        let pointHeight = max(1, Int(roundedPointHeight))
        let pixelWidth = pointWidth * uiScale
        let pixelHeight = pointHeight * uiScale

        guard pixelWidth <= Int(UInt16.max),
              pixelHeight <= Int(UInt16.max),
              pointWidth <= Int(UInt16.max),
              pointHeight <= Int(UInt16.max) else { return nil }
        return RemoteDisplaySize(
            pixelWidth: UInt16(pixelWidth),
            pixelHeight: UInt16(pixelHeight),
            pointWidth: UInt16(pointWidth),
            pointHeight: UInt16(pointHeight))
    }
}
