import Foundation

/// 照片信息里各种数值的「人读得懂」的写法。纯函数，单元测试覆盖。
nonisolated enum ExifFormatter {
    static let minus = "−"

    // MARK: - 曝光

    /// 0.008333 → 1/120 秒；2.5 → 2.5 秒。
    static func exposureTime(_ seconds: Double) -> String {
        guard seconds > 0, seconds.isFinite else { return MetaValue.trim(seconds) + " 秒" }
        if seconds >= 1 { return MetaValue.trim(seconds, digits: 1) + " 秒" }
        let denominator = 1 / seconds
        let rounded = denominator.rounded()
        if abs(denominator - rounded) < max(0.05, rounded * 0.01) { return "1/\(Int(rounded)) 秒" }
        return "1/\(MetaValue.trim(denominator, digits: 1)) 秒"
    }

    /// ƒ/1.8、ƒ/1.78、ƒ/11。
    static func fNumber(_ value: Double) -> String {
        "ƒ/" + MetaValue.trim(value, digits: 2)
    }

    /// APEX 光圈值 → ƒ 值（F = 2^(Av/2)）。
    static func apertureFromAPEX(_ av: Double) -> String {
        fNumber((pow(2, av / 2) * 100).rounded() / 100)
    }

    /// APEX 快门值 → 秒（T = 2^(−Tv)）。
    static func shutterFromAPEX(_ tv: Double) -> String {
        exposureTime(pow(2, -tv))
    }

    /// −0.33 → −1/3 EV；0.7 → +0.7 EV；0 → ±0 EV；−1.33 → −1 1/3 EV。
    static func exposureBias(_ value: Double) -> String {
        guard abs(value) >= 0.005 else { return "±0 EV" }
        let sign = value < 0 ? minus : "+"
        let magnitude = abs(value)
        let thirds = (magnitude * 3).rounded()
        if abs(magnitude * 3 - thirds) < 0.03, Int(thirds) % 3 != 0 {
            let whole = Int(thirds) / 3
            let fraction = "\(Int(thirds) % 3)/3"
            return sign + (whole > 0 ? "\(whole) \(fraction)" : fraction) + " EV"
        }
        return sign + MetaValue.trim(magnitude, digits: 1) + " EV"
    }

    /// 6.765 → 6.77 mm；带等效焦距时「6.77 mm（等效 26 mm）」。
    static func focalLength(_ millimeters: Double, equivalent: Double? = nil) -> String {
        let base = MetaValue.trim(millimeters, digits: 2) + " mm"
        guard let equivalent, equivalent > 0, abs(equivalent - millimeters) >= 0.5 else { return base }
        return base + "（等效 \(MetaValue.trim(equivalent, digits: 0)) mm）"
    }

    /// [24, 70, 2.8, 2.8] → 24–70 mm ƒ/2.8；[6.765, 6.765, 1.78, 1.78] → 6.77 mm ƒ/1.78。
    static func lensSpecification(_ values: [Double]) -> String? {
        guard values.count >= 2 else { return nil }
        func valid(_ value: Double) -> Bool { value.isFinite && value > 0 }
        var parts: [String] = []
        let (minFocal, maxFocal) = (values[0], values[1])
        if valid(minFocal) {
            parts.append(valid(maxFocal) && abs(maxFocal - minFocal) > 0.01
                ? "\(MetaValue.trim(minFocal, digits: 2))–\(MetaValue.trim(maxFocal, digits: 2)) mm"
                : "\(MetaValue.trim(minFocal, digits: 2)) mm")
        }
        if values.count >= 4 {
            let (minF, maxF) = (values[2], values[3])
            if valid(minF) {
                parts.append(valid(maxF) && abs(maxF - minF) > 0.01
                    ? "ƒ/\(MetaValue.trim(minF, digits: 2))–\(MetaValue.trim(maxF, digits: 2))"
                    : fNumber(minF))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// 闪光灯（EXIF Flash 位字段）拆开写：是否闪光、模式、回闪、防红眼。
    static func flash(_ value: Int) -> String {
        if value & 0x20 != 0 { return "没有闪光灯" }
        var parts = [value & 0x01 != 0 ? "闪光" : "未闪光"]
        switch (value >> 3) & 0x03 {
        case 1: parts.append("强制闪光")
        case 2: parts.append("强制关闭")
        case 3: parts.append("自动模式")
        default: break
        }
        switch (value >> 1) & 0x03 {
        case 2: parts.append("未检测到回闪")
        case 3: parts.append("检测到回闪")
        default: break
        }
        if value & 0x40 != 0 { parts.append("防红眼") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 时间

    /// EXIF 时间「2026:10:01 17:42:08」+ 时区「+08:00」+ 亚秒「12」→「2026 年 10 月 1 日 周四 17:42:08.12（UTC+8）」。
    /// 照片记录的是拍摄地的时间，原样显示，不换算成本机时区；没有时区信息就写「时区未知」，不去猜。
    static func exifDate(_ text: String, offset: String? = nil, subsecond: String? = nil) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        let digits = trimmed.split { !$0.isNumber }.compactMap { Int($0) }
        guard digits.count >= 3, (1...9999).contains(digits[0]), (1...12).contains(digits[1]), (1...31).contains(digits[2]) else { return trimmed }
        var components = DateComponents(year: digits[0], month: digits[1], day: digits[2])
        if digits.count >= 6 { (components.hour, components.minute, components.second) = (digits[3], digits[4], digits[5]) }
        var text = dateText(components)
        if components.hour != nil, let subsecond = subsecond?.trimmingCharacters(in: .whitespaces), !subsecond.isEmpty, subsecond.allSatisfy(\.isNumber) {
            text += "." + subsecond
        }
        guard components.hour != nil else { return text }
        return text + "（\(timeZoneText(offset))）"
    }

    /// IPTC：日期「20261001」，时间「174208+0800」→「2026 年 10 月 1 日 周四 17:42:08（UTC+8）」。
    static func iptcDate(_ date: String, time: String?) -> String {
        let digits = date.filter(\.isNumber)
        guard digits.count == 8, let year = Int(digits.prefix(4)), let month = Int(digits.dropFirst(4).prefix(2)),
              let day = Int(digits.suffix(2)), (1...12).contains(month), (1...31).contains(day) else { return date }
        var components = DateComponents(year: year, month: month, day: day)
        var offset: String?
        if let time = time?.trimmingCharacters(in: .whitespaces), time.count >= 6 {
            let clock = time.prefix(6).compactMap { $0.wholeNumberValue }
            if clock.count == 6 {
                components.hour = clock[0] * 10 + clock[1]
                components.minute = clock[2] * 10 + clock[3]
                components.second = clock[4] * 10 + clock[5]
            }
            let zone = time.dropFirst(6)
            if zone.count == 5, let sign = zone.first, sign == "+" || sign == "-" {
                offset = "\(sign)\(zone.dropFirst().prefix(2)):\(zone.suffix(2))"
            }
        }
        let text = dateText(components)
        return components.hour == nil ? text : text + "（\(timeZoneText(offset))）"
    }

    /// 「2026 年 10 月 1 日 周四 17:42:08」。
    static func dateText(_ components: DateComponents) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var result = "\(components.year ?? 0) 年 \(components.month ?? 0) 月 \(components.day ?? 0) 日"
        if let date = calendar.date(from: DateComponents(year: components.year, month: components.month, day: components.day)) {
            let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            result += " " + weekdays[calendar.component(.weekday, from: date) - 1]
        }
        if let hour = components.hour, let minute = components.minute {
            result += String(format: " %02d:%02d:%02d", hour, minute, components.second ?? 0)
        }
        return result
    }

    /// 「+08:00」→「UTC+8」；「-05:30」→「UTC−5:30」；nil →「时区未知」。
    static func timeZoneText(_ offset: String?) -> String {
        guard let offset = offset?.trimmingCharacters(in: .whitespaces), offset.count >= 3,
              let sign = offset.first, sign == "+" || sign == "-" else { return "时区未知" }
        let parts = offset.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard let hours = parts.first else { return "时区未知" }
        let minutes = parts.count > 1 ? parts[1] : 0
        if hours == 0, minutes == 0 { return "UTC" }
        return "UTC" + (sign == "-" ? minus : "+") + "\(hours)" + (minutes > 0 ? String(format: ":%02d", minutes) : "")
    }

    /// 一般日期（文件时间、C2PA 时间）：按本机时区显示。
    static func localDate(_ date: Date) -> String {
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        components.calendar = nil
        let offset = TimeZone.current.secondsFromGMT(for: date)
        let sign = offset < 0 ? "-" : "+"
        let text = String(format: "%@%02d:%02d", sign, abs(offset) / 3600, abs(offset) % 3600 / 60)
        return dateText(components) + "（\(timeZoneText(text))）"
    }

    // MARK: - 位置

    /// 31.2304 N → 31°13′49.4″ N（31.230400°）。
    static func coordinate(_ value: Double, ref: String?, positive: String, negative: String) -> String {
        var signed = value
        if let ref = ref?.uppercased(), ref == negative { signed = -abs(value) }
        let hemisphere = signed < 0 ? negative : positive
        let magnitude = abs(signed)
        let degrees = Int(magnitude)
        let minutesValue = (magnitude - Double(degrees)) * 60
        var minutes = Int(minutesValue)
        var seconds = (minutesValue - Double(minutes)) * 60
        if seconds >= 59.95 { seconds = 0; minutes += 1 }
        let dms = String(format: "%d°%02d′%04.1f″ %@", degrees, minutes, seconds, hemisphere)
        return dms + String(format: "（%.6f°）", signed)
    }

    /// 带方向的十进制坐标（北纬、东经为正）。
    static func signedCoordinate(_ value: Double, ref: String?, negative: String) -> Double {
        (ref?.uppercased() == negative) ? -abs(value) : value
    }

    /// 海拔：参考 0 为海平面以上，1 为以下。
    static func altitude(_ meters: Double, ref: Int?) -> String {
        (ref == 1 ? "海平面以下 " : "海平面以上 ") + MetaValue.trim(meters, digits: 1) + " 米"
    }

    /// 271.3 → 271.3°（西）；参考 M 为磁北。
    static func direction(_ degrees: Double, ref: String?) -> String {
        let names = ["北", "东北", "东", "东南", "南", "西南", "西", "西北"]
        let normalized = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let name = names[Int((normalized + 22.5) / 45) % 8]
        let reference = ref?.uppercased() == "M" ? "，磁北" : ""
        return MetaValue.trim(degrees, digits: 1) + "°（\(name)\(reference)）"
    }

    static func speed(_ value: Double, ref: String?) -> String {
        let unit = switch ref?.uppercased() {
        case "M": "英里/时"
        case "N": "节"
        default: "km/h"
        }
        return MetaValue.trim(value, digits: 1) + " " + unit
    }

    /// GPS 时间（UTC）：时间可能是「09:42:08」或 [9, 42, 8]，日期「2026:10:01」。
    static func gpsTime(_ time: MetaValue, date: String?) -> String {
        var clock: String
        if let values = time.arrayValue?.compactMap(\.doubleValue), values.count >= 3 {
            clock = String(format: "%02d:%02d:%02d", Int(values[0]), Int(values[1]), Int(values[2]))
        } else {
            clock = time.rawText
        }
        if let date, !date.isEmpty {
            clock = date.replacingOccurrences(of: ":", with: "-") + " " + clock
        }
        return clock + " UTC"
    }

    // MARK: - 透明

    /// 「有透明背景：42% 的像素完全透明」「没有透明通道：看到的棋盘格是画出来的」。
    static func transparency(_ value: PhotoMetadata.Transparency) -> String {
        guard value.hasAlphaChannel else { return "没有透明通道：看到的棋盘格是画出来的" }
        let approximate = value.isApproximate ? "约 " : ""
        if value.clearFraction > 0 {
            var text = "有透明背景：\(approximate)\(percent(value.clearFraction)) 的像素完全透明"
            if value.translucentFraction > 0 { text += "，\(percent(value.translucentFraction)) 半透明" }
            return text
        }
        if value.translucentFraction > 0 {
            return "有半透明像素（\(approximate)\(percent(value.translucentFraction))），没有完全透明的地方"
        }
        return "有透明通道，但所有像素都不透明：看到的棋盘格是画出来的"
    }

    /// 0.4213 → 42%；0.0005 → 不到 0.1%；1 → 100%。
    static func percent(_ fraction: Double) -> String {
        if fraction <= 0 { return "0%" }
        if fraction < 0.001 { return "不到 0.1%" }
        if fraction >= 1 { return "100%" }
        let value = fraction * 100
        if value >= 99.5 { return "超过 99.5%" }
        return (value < 10 ? MetaValue.trim(value, digits: 1) : MetaValue.trim(value.rounded(), digits: 0)) + "%"
    }

    // MARK: - 其他

    /// [2, 3, 2] / [0x30, 0x32, 0x33, 0x32] / "0232" → 2.32；GPS [2, 2, 0, 0] → 2.2.0.0。
    static func version(_ value: MetaValue, dotted: Bool = false) -> String {
        if let numbers = value.arrayValue?.compactMap(\.intValue), !numbers.isEmpty {
            // 字符写法（"0232" 的 ASCII 码）
            if numbers.allSatisfy({ (0x30...0x39).contains($0) }) {
                return version(.string(String(numbers.map { Character(UnicodeScalar(UInt8($0))) })))
            }
            if dotted { return numbers.map(String.init).joined(separator: ".") }
            guard let major = numbers.first else { return value.rawText }
            return "\(major)." + numbers.dropFirst().map(String.init).joined()
        }
        if let text = value.stringValue, text.count == 4, text.allSatisfy(\.isNumber) {
            let major = Int(text.prefix(2)) ?? 0
            return "\(major).\(text.suffix(2))"
        }
        return value.rawText
    }

    /// 像素分量 [1, 2, 3, 0] → Y Cb Cr。
    static func components(_ values: [Int]) -> String {
        let names = [1: "Y", 2: "Cb", 3: "Cr", 4: "R", 5: "G", 6: "B"]
        let text = values.compactMap { names[$0] }.joined(separator: " ")
        return text.isEmpty ? "—" : text
    }

    static func fileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let text = formatter.string(fromByteCount: bytes)
        return bytes >= 1024 ? text + "（\(bytes.formatted()) 字节）" : text
    }

    static func dataSize(_ bytes: Int) -> String {
        "二进制数据 · " + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// 4032 × 3024 → 1220 万像素。
    static func megapixels(width: Int, height: Int) -> String {
        let pixels = Double(width * height)
        if pixels >= 1_000_000 {
            return "\(MetaValue.trim((pixels / 10_000).rounded(), digits: 0)) 万像素"
        }
        return "\(Int(pixels).formatted()) 像素"
    }

    static func distance(_ meters: Double) -> String {
        if meters >= 4_294_967_295 || meters.isInfinite { return "无穷远" }
        if meters < 1 { return MetaValue.trim(meters * 100, digits: 1) + " 厘米" }
        return MetaValue.trim(meters, digits: 2) + " 米"
    }

    /// 一般数字：最多 4 位小数。
    static func number(_ value: Double) -> String {
        MetaValue.trim(value, digits: 4)
    }

    /// 去掉字符串两头的空白和 \0。
    static func cleanText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
    }
}
