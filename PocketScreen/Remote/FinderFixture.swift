import UIKit

/// Synthetic desktop for Simulator UI runs. Separate layers keep pointer
/// motion and scrolling independent of wallpaper and text rasterization.
@MainActor
final class FinderFixture {
    private let root = CALayer()
    private let window = CALayer()
    private let clip = CALayer()
    private let files = CALayer()
    private let search = CALayer()
    private let secondSearch: CALayer?
    private var density: CGFloat = 1
    private var pressed = false
    private var drag: CGPoint?
    private var lastPosition: CGPoint?
    private var focused: CALayer?
    private var keyboardTarget: CALayer?
    private var queries = ["", ""]
    private var beforeFocus: CGImage?
    private var searchImage: CGImage?
    private var secondImage: CGImage?

    var fieldContents: String? {
        secondSearch == nil ? nil : "A:\(queries[0]) B:\(queries[1])"
    }

    init(testFocus: Bool = false) {
        secondSearch = testFocus ? CALayer() : nil
        root.anchorPoint = .zero
        root.addSublayer(window)
        window.addSublayer(clip)
        window.addSublayer(search)
        if let secondSearch { window.addSublayer(secondSearch) }
        clip.addSublayer(files)
        clip.masksToBounds = true
        window.shadowColor = UIColor.black.cgColor
        window.shadowOpacity = 0.32
        window.shadowRadius = 22
        window.shadowOffset = CGSize(width: 0, height: 10)
    }

    func render(in display: CALayer, workspace: CGSize, density: CGFloat) {
        self.density = density
        let w = workspace.width, h = workspace.height
        let wide = w > h
        drag = nil
        pressed = false
        lastPosition = nil
        root.bounds = CGRect(origin: .zero, size: workspace)
        if root.superlayer == nil { display.addSublayer(root) }
        window.frame = CGRect(x: (wide ? 0.135 : 0.055) * w, y: 0.25 * h - 28,
                              width: (wide ? 0.68 : 0.85) * w, height: max(200, 0.55 * h)).integral
        window.shadowPath = UIBezierPath(roundedRect: window.bounds, cornerRadius: 17).cgPath
        let side = min(180, (window.bounds.width * 0.24).rounded())
        let searchWidth = min(254, (wide ? 0.20 : 0.34) * w)
        search.frame = CGRect(x: 0.7 * w - window.frame.minX - searchWidth / 2, y: 8,
                              width: searchWidth, height: 40).integral
        if let secondSearch {
            let width = min(searchWidth, w * 0.16)
            secondSearch.frame = CGRect(x: 0.3 * w - window.frame.minX - width / 2, y: 8,
                                        width: width, height: 40).integral
        }
        clip.frame = CGRect(x: side, y: 56, width: max(1, window.bounds.width - side),
                            height: max(1, window.bounds.height - 84))
        let columns = max(2, Int(clip.bounds.width / 110))
        clip.bounds.origin = .zero
        let rows = (names.count + columns - 1) / columns
        files.frame = CGRect(x: 0, y: 0, width: clip.bounds.width, height: CGFloat(rows * 110))
        display.contents = image(workspace) { self.drawDesktop($0, size: workspace) }
        window.contents = image(window.bounds.size) { _ in self.drawWindow(side: side) }
        files.contents = image(files.bounds.size) { _ in self.drawFiles(columns: columns) }
        updateSearch()
        beforeFocus = nil
        layout(in: display.bounds)
    }

    func layout(in bounds: CGRect) {
        guard !root.bounds.isEmpty else { return }
        root.setAffineTransform(.init(scaleX: bounds.width / root.bounds.width, y: bounds.height / root.bounds.height))
    }

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / density - window.frame.minX, y: point.y / density - window.frame.minY)
    }

    private func field(at p: CGPoint) -> CALayer? {
        if search.frame.contains(p) { return search }
        if let secondSearch, secondSearch.frame.contains(p) { return secondSearch }
        return nil
    }

    func pointer(_ point: CGPoint, mask: UInt8) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let p = local(point)
        if mask == 0 { lastPosition = p }
        if mask == 1 && !pressed {
            let hit = field(at: p)
            // The focus fixture paints the caret at the click but routes keys using
            // the last unpressed pointer position. A missing move can leave them apart.
            keyboardTarget = secondSearch == nil ? hit : field(at: lastPosition ?? p)
            beforeFocus = hit === search ? searchImage : secondImage
            if focused !== hit { focused = hit; updateSearch() }
            if hit == nil && window.bounds.contains(p) && p.y < 56 { drag = p }
        }
        if let drag {
            var frame = window.frame
            frame.origin.x = min(max(0, point.x / density - drag.x), root.bounds.width - frame.width)
            frame.origin.y = max(30, min(point.y / density - drag.y, root.bounds.height - frame.height))
            window.frame = frame
        }
        pressed = mask == 1
        if !pressed { drag = nil }
    }

    func scroll(at point: CGPoint, delta: CGPoint) {
        guard clip.frame.contains(local(point)) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clip.bounds.origin.y = max(0, min(files.bounds.height - clip.bounds.height, clip.bounds.minY - delta.y))
        CATransaction.commit()
    }

    func type(_ key: UInt32) {
        guard let keyboardTarget else { return }
        let index = keyboardTarget === search ? 0 : 1
        var query = queries[index]
        switch key {
        case 0xff08: if !query.isEmpty { query.removeLast() }
        case 0xff1b: query = ""
        case 32...126, 160...255, 0x01000100...0x0110ffff:
            if let scalar = Unicode.Scalar(key & 0x00ff_ffff) { query.unicodeScalars.append(scalar) }
        default: return
        }
        queries[index] = query
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateSearch()
        CATransaction.commit()
    }

    func detectTextInput(at point: CGPoint) async -> Bool {
        guard let old = beforeFocus, let focused,
              let new = focused === search ? searchImage : secondImage else { return false }
        let p = local(point)
        let pixel = CGPoint(x: (p.x - focused.frame.minX) * density, y: (p.y - focused.frame.minY) * density)
        let region = CGRect(x: 0, y: 0, width: old.width, height: old.height)
        let previous = await TextFocusSample.read(.image(old, region), at: pixel, previous: nil, textCursor: false)
        let sample = await TextFocusSample.read(.image(new, region), at: pixel, previous: previous, textCursor: true)
        return sample?.focused == true
    }

    private func image(_ size: CGSize, drawing: (CGContext) -> Void) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = density
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { drawing($0.cgContext) }.cgImage
    }

    private func updateSearch() {
        drawSearch(search, query: queries[0])
        if let secondSearch { drawSearch(secondSearch, query: queries[1]) }
    }

    private func drawSearch(_ layer: CALayer, query: String) {
        let active = focused === layer
        let field = layer.bounds.insetBy(dx: 6, dy: 6)
        let rendered = image(layer.bounds.size) { _ in
            self.fill(field, active ? .white : self.ink(0xf0f0f4), radius: 8)
            if active {
                self.ink(0x3e94ff).setStroke()
                let path = UIBezierPath(roundedRect: field.insetBy(dx: -1, dy: -1), cornerRadius: 9)
                path.lineWidth = 2.5
                path.stroke()
            }
            self.icon("magnifyingglass", at: CGPoint(x: 22, y: 20), size: 13, color: .gray)
            let value = query.isEmpty ? self.localized("Search", "搜索") : String(query.suffix(12))
            let length = self.label(value, 35, 20, 13, color: query.isEmpty ? .gray : .black)
            if active {
                let x = query.isEmpty ? 33 : min(36 + length, field.maxX - 5)
                self.fill(CGRect(x: x, y: 12, width: 1.5, height: 16), .systemBlue)
            }
        }
        layer.contents = rendered
        if layer === search { searchImage = rendered } else { secondImage = rendered }
    }

    private let chinese = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
    private func localized(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    private func ink(_ rgb: Int, _ alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }

    private func fill(_ rect: CGRect, _ color: UIColor, radius: CGFloat = 0) {
        color.setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
    }

    private func shade(_ path: UIBezierPath, from top: UIColor, to bottom: UIColor) {
        guard let context = UIGraphicsGetCurrentContext(),
              let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: [top.cgColor, bottom.cgColor] as CFArray, locations: nil) else { return }
        context.saveGState()
        path.addClip()
        context.drawLinearGradient(gradient, start: path.bounds.origin,
                                   end: CGPoint(x: path.bounds.minX, y: path.bounds.maxY), options: [])
        context.restoreGState()
    }

    @discardableResult
    private func label(_ text: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat,
                       _ weight: UIFont.Weight = .regular, color: UIColor = .black, centered: Bool = false) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size, weight: weight),
                                                        .foregroundColor: color]
        let bounds = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: CGPoint(x: centered ? x - bounds.width / 2 : x, y: y - bounds.height / 2),
                                withAttributes: attributes)
        return bounds.width
    }

    private func icon(_ symbol: String, at center: CGPoint, size: CGFloat, color: UIColor = .white) {
        let config = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
        guard let glyph = UIImage(systemName: symbol, withConfiguration: config) else { return }
        glyph.withTintColor(color, renderingMode: .alwaysOriginal).draw(
            at: CGPoint(x: center.x - glyph.size.width / 2, y: center.y - glyph.size.height / 2))
    }

    private func drawWindow(side: CGFloat) {
        let rect = window.bounds
        let w = rect.width
        UIBezierPath(roundedRect: rect, cornerRadius: 17).addClip()
        fill(rect, .white)
        fill(CGRect(x: 0, y: 0, width: side, height: rect.height), ink(0xedecf4))
        for (index, color) in [0xff5f57, 0xffbd2e, 0x28c840].enumerated() {
            fill(CGRect(x: 20 + 20 * index, y: 22, width: 13, height: 13), ink(color), radius: 6.5)
        }
        let list = [("clock", "Recents", "最近使用"), ("square.grid.2x2", "Applications", "应用程序"),
                    ("menubar.dock.rectangle", "Desktop", "桌面"), ("doc", "Documents", "文稿"),
                    ("arrow.down.circle", "Downloads", "下载"), ("icloud", "iCloud Drive", "iCloud 云盘"),
                    ("network", "Network", "网络"), ("trash", "Trash", "废纸篓")]
        for (index, item) in list.enumerated() {
            let y = CGFloat(index * 31 + 76) + (index > 4 ? 16 : 0)
            guard y < rect.height - 16 else { break }
            if index == 3 { fill(CGRect(x: 10, y: y - 14, width: side - 20, height: 28), ink(0xD8D7E0), radius: 8) }
            icon(item.0, at: CGPoint(x: 28, y: y), size: 14, color: ink(0x007aff))
            if side > 116 { label(localized(item.1, item.2), 45, y, 13, .medium, color: ink(0x34333a)) }
        }
        if let secondSearch {
            let middle = (secondSearch.frame.maxX + search.frame.minX) / 2
            label(localized("Documents", "文稿"), middle, 28, 16, .semibold, color: ink(0x303039), centered: true)
        } else {
            let gray = ink(0x5f606a)
            icon("chevron.left", at: CGPoint(x: side + 22, y: 28), size: 14, color: gray)
            icon("chevron.right", at: CGPoint(x: side + 53, y: 28), size: 14, color: .lightGray)
            let title = label(localized("Documents", "文稿"), side + 78, 28, 16, .semibold, color: ink(0x303039))
            for (index, symbol) in ["ellipsis.circle", "square.and.arrow.up", "square.grid.2x2", "list.bullet"].enumerated() {
                let x = search.frame.minX - 23 - 38 * CGFloat(index)
                if x > side + 100 + title { icon(symbol, at: CGPoint(x: x, y: 28), size: 16, color: gray) }
            }
        }
        for y in [CGFloat(55), rect.maxY - 28] {
            fill(CGRect(x: side, y: y, width: w - side, height: 0.5), ink(0xd9d9e0))
        }
        label(localized("\(names.count) items", "\(names.count) 个项目"), (side + w) / 2,
              rect.maxY - 14, 12, color: .gray, centered: true)
    }

    private let names = ["Design", "Downloads", "Journal", "Music", "Notes", "Photos", "Projects", "Travel",
                         "Archive", "Studio", "Work", "Ideas", "Workshop", "Release", "Schedule", "Summer",
                         "Letters", "Samples", "Media", "Contact", "Sketch", "Orchard", "Winter", "Plan",
                         "Review", "Roadmap", "Guides", "Morning", "Draft", "Outline", "Porch", "2026",
                         "Keyboard", "Coast", "Personal", "Backup"]

    private func drawFiles(columns: Int) {
        let width = files.bounds.width / CGFloat(columns)
        for (index, name) in names.enumerated() {
            let x = width * (CGFloat(index % columns) + 0.5)
            let y = CGFloat(index / columns * 110 + 47)
            var filename = name
            if index < 6 || index % 8 == 2 {
                folder(x, y)
            } else if index % 3 == 0 {
                let rect = CGRect(x: x - 34, y: y - 24, width: 68, height: 48)
                fill(rect.insetBy(dx: -2, dy: -2), ink(0xdadbe5), radius: 4)
                fill(rect, ink(index % 2 == 0 ? 0x8faeef : 0xff9766), radius: 3)
                icon("mountain.2.fill", at: CGPoint(x: x, y: y), size: 29)
                filename += ".jpg"
            } else {
                let tint = ink(index % 2 == 0 ? 0xee634d : 0x4c80dd)
                fill(CGRect(x: x - 22, y: y - 29, width: 44, height: 58), ink(0xe1e4eb), radius: 5)
                fill(CGRect(x: x - 21, y: y - 28, width: 42, height: 56), .white, radius: 4)
                for line in 0..<5 {
                    fill(CGRect(x: x - 14, y: y - 19 + CGFloat(line * 5), width: line == 4 ? 16 : 28, height: 2),
                         ink(0xb0b6c0))
                }
                let ext = index % 2 == 0 ? "pdf" : "txt"
                fill(CGRect(x: x - 25, y: y + 6, width: 32, height: 15), tint, radius: 3)
                label(ext.uppercased(), x - 9, y + 13.5, 9, .bold, color: .white, centered: true)
                filename += "." + ext
            }
            label(filename, x, y + 43, 13, .medium, color: ink(0x262636), centered: true)
        }
    }

    private func folder(_ x: CGFloat, _ y: CGFloat) {
        let context = UIGraphicsGetCurrentContext()
        context?.saveGState()
        context?.setShadow(offset: .init(width: 0, height: 1), blur: 3, color: ink(0x1a437f, 0.22).cgColor)
        fill(CGRect(x: x - 32, y: y - 25, width: 29, height: 15), ink(0x1a8ddb), radius: 5)
        fill(CGRect(x: x - 32, y: y - 21, width: 64, height: 47), ink(0x1980d9), radius: 5)
        context?.restoreGState()
        fill(CGRect(x: x - 30, y: y - 17, width: 60, height: 26), ink(0xd0f8ff), radius: 3)
        let front = UIBezierPath(roundedRect: CGRect(x: x - 32, y: y - 15, width: 64, height: 40), cornerRadius: 5)
        shade(front, from: ink(0x84d8ff), to: ink(0x38a0F5))
    }

    private func drawDesktop(_ context: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [0x333976, 0xa989c9, 0xff9d83, 0xffda9e, 0x8790ce, 0x243258].map {
                                      ink($0).cgColor
                                  } as CFArray, locations: [0, 0.19, 0.39, 0.53, 0.68, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        ornaments(context, size: size)
        fill(CGRect(x: 0, y: 0, width: w, height: 29), ink(0x282037, 0.15))
        label("", 19, 14, 18, .semibold, color: .white)
        label(localized("Finder", "访达"), 54, 14, 14, .bold, color: .white)
        if w > 700 {
            label(localized("File     Edit     View     Go     Window     Help", "文件    编辑    显示    前往    窗口    帮助"),
                  120, 14, 14, .medium, color: .white)
        }
        label(localized("Fri Dec 25    9:41", "12月25日 周五  9:41"), w - 82, 14, 13, .medium, color: .white, centered: true)
        for (i, s) in ["switch.2", "magnifyingglass", "wifi", "battery.100"].enumerated() {
            icon(s, at: CGPoint(x: w - 173 - CGFloat(i * 35), y: 14), size: 13)
        }
        let apps = ["face.smiling", "safari.fill", "message.fill", "envelope.fill", "map.fill", "camera.macro",
                    "video.fill", "calendar", "checklist", "note.text", "music.note", "hammer.fill", "gearshape.fill", "trash.fill"]
        let colors = [0x1289ed, 0x1aacfb, 0x37cf58, 0x148bff, 0x36be86, 0xf8873d, 0x31d24b,
                      0xf54b50, 0x658add, 0xf4b821, 0xff3966, 0x368ff8, 0x676875, 0xb5afbf]
        let step = min(60, w * 0.88 / CGFloat(apps.count))
        let left = (w - step * CGFloat(apps.count)) / 2
        let dock = CGRect(x: left - 7, y: h - step - 16, width: w - 2 * left + 14, height: step + 9)
        fill(dock, ink(0xfbfbff, 0.32), radius: step * 0.34)
        for (index, symbol) in apps.enumerated() {
            let x = left + step * (CGFloat(index) + 0.5)
            let center = CGPoint(x: x, y: dock.midY - 2)
            let tile = CGRect(x: x - 0.415 * step, y: center.y - 0.415 * step, width: 0.83 * step, height: 0.83 * step)
            context.saveGState()
            context.setShadow(offset: .init(width: 0, height: 1), blur: 2, color: ink(0x080d32, 0.29).cgColor)
            fill(tile, ink(colors[index]), radius: step * 0.2)
            context.restoreGState()
            shade(UIBezierPath(roundedRect: tile, cornerRadius: step * 0.2),
                  from: ink(0xffffff, 0.30), to: ink(0x0c1648, 0.08))
            icon(symbol, at: center, size: step * 0.43)
            if [0, 1, 3, 10].contains(index) {
                fill(CGRect(x: x - 2, y: dock.maxY - 7, width: 4, height: 4), .white, radius: 2)
            }
        }
    }

    private func ornaments(_ context: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let sun = CGPoint(x: w * (w > h ? 0.865 : 0.69), y: h * (w > h ? 0.389 : 0.465))
        let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [ink(0xffe49c, 0.95).cgColor, ink(0xff8370, 0).cgColor] as CFArray,
                              locations: [0, 1])!
        context.drawRadialGradient(glow, startCenter: sun, startRadius: 0, endCenter: sun,
                                   endRadius: w * 0.43, options: [])
        let radius = min(w, h) * 0.033
        fill(CGRect(x: sun.x - radius, y: sun.y - radius, width: radius * 2, height: radius * 2),
             ink(0xfff7cf), radius: radius)
        // Reproducible striations in the water and overlapping coastal ridges.
        for i in 0..<670 {
            let t = CGFloat(i) / 670
            let x = w * (0.5 + 0.49 * sin(331 * t))
            let y = h * (0.53 + 0.47 * t)
            let reflection = abs(x - sun.x) < (0.02 + 0.12 * t) * w
            let color = reflection ? ink(0xffdec6, 0.38) : ink(0xf6e9ff, 0.11)
            fill(CGRect(x: x, y: y, width: (6 + 15 * (1 + sin(t * 175))), height: 1 + t * 1.5), color)
        }
        for (index, rgb) in [0xda7581, 0xb85976, 0x763c68, 0x443561, 0x272952, 0x161c3b].enumerated() {
            let i = CGFloat(index)
            let right = index % 2 == 1
            let path = UIBezierPath()
            let bottom = h * (0.55 + i * i * 0.019)
            let span = w * (1 - i * 0.126)
            path.move(to: CGPoint(x: right ? w : 0, y: bottom + h * 0.018))
            for j in 0...300 {
                let t = CGFloat(j) / 300
                let x = right ? w - t * span : t * span
                let wave = 0.045 * sin(13 * t + i * 3) + 0.02 * sin(37 * t + i) + 0.008 * cos(79 * t)
                let detail = 0.003 * sin(t * 230 + i) + 0.0015 * cos(t * 578 + i)
                let y = bottom - h * (1 - t) * (0.13 + 0.015 * i + wave + detail)
                path.addLine(to: CGPoint(x: x, y: y))
            }
            for j in stride(from: 100, through: 0, by: -1) {
                let t = CGFloat(j) / 100
                let x = right ? w - t * span : t * span
                let ripple = 0.005 * cos(t * 19 + i) + 0.003 * sin(94 * t) + 0.001 * cos(371 * t)
                path.addLine(to: CGPoint(x: x, y: bottom + h * (1 - t) * (0.013 + ripple)))
            }
            path.close()
            shade(path, from: ink(rgb), to: ink(rgb, 0.63))
        }
        for (index, title) in ["Studio", "Media", "Travel"].enumerated() {
            let y = CGFloat(82 + index * 101)
            let x = w - 53
            folder(x, y)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: ink(0x060729, 0.96).cgColor)
            label(title, x, y + 42, 13, .medium, color: .white, centered: true)
            context.restoreGState()
        }
        let tile = min(148, (window.frame.minY - 53).rounded(), w * 0.22)
        guard tile >= 84 else { return }
        context.saveGState()
        context.translateBy(x: 24, y: 42)
        context.scaleBy(x: tile / 148, y: tile / 148)
        fill(CGRect(x: 0, y: 0, width: 148, height: 148), ink(0xfffbff, 0.87), radius: 24)
        label(localized("FRIDAY", "星期五"), 17, 23, 12, .bold, color: ink(0xef4b49))
        label("25", 15, 56, 45, .regular, color: ink(0x333140))
        label(localized("December", "十二月"), 17, 100, 17, .semibold, color: ink(0x373343))
        label(localized("2026", "2026 年"), 17, 121, 14, .medium, color: ink(0x736d85))
        context.translateBy(x: 161, y: 0)
        shade(UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 148, height: 148), cornerRadius: 24),
              from: ink(0x204680, 0.85), to: ink(0x6f9cde, 0.88))
        label(localized("Monterey", "蒙特雷"), 16, 23, 15, .medium, color: .white)
        label("18°", 14, 57, 44, .light, color: .white)
        icon("sun.max.fill", at: CGPoint(x: 27, y: 93), size: 18, color: ink(0xffd659))
        label(localized("Clear", "晴朗"), 16, 116, 14, .semibold, color: .white)
        label(localized("H:20°  L:13°", "最高 20°  最低 13°"), 16, 132, 12, .medium, color: .white)
        context.restoreGState()
    }
}
