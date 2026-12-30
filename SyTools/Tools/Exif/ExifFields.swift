import Foundation

/// 详细信息的分组（显示顺序）。
nonisolated enum ExifGroup: String, CaseIterable, Sendable {
    case camera, exposure, time, location, provenance, description, image, color, auxiliary, file, format, maker, xmp, other

    var title: String {
        switch self {
        case .camera: "相机与镜头"
        case .exposure: "曝光"
        case .time: "时间"
        case .location: "位置"
        case .provenance: "来源"
        case .description: "描述与版权"
        case .image: "图像"
        case .color: "色彩"
        case .auxiliary: "附带的图像"
        case .file: "文件"
        case .format: "格式细节"
        case .maker: "厂商私有信息"
        case .xmp: "XMP"
        case .other: "其他"
        }
    }

    var symbol: String {
        switch self {
        case .camera: "camera"
        case .exposure: "camera.aperture"
        case .time: "clock"
        case .location: "location"
        case .provenance: "checkmark.seal"
        case .description: "text.quote"
        case .image: "photo"
        case .color: "paintpalette"
        case .auxiliary: "square.stack.3d.up"
        case .file: "doc"
        case .format: "gearshape.2"
        case .maker: "building.2"
        case .xmp: "chevron.left.forwardslash.chevron.right"
        case .other: "ellipsis.circle"
        }
    }

    /// 默认展开的组：常看的。厂商私有、XMP、格式细节、其他默认折叠。
    var expandedByDefault: Bool {
        switch self {
        case .maker, .xmp, .format, .other: false
        default: true
        }
    }
}

/// 一个字段怎么写。
nonisolated enum FieldFormat: Sendable {
    case text
    case number(unit: String?)
    case integer(unit: String?)
    case exposureTime
    case fNumber
    case apertureAPEX
    case shutterAPEX
    case brightness
    case exposureBias
    case focalLength
    case iso
    /// EXIF 时间；括号里是同组里的时区、亚秒字段名。
    case exifDate(offset: String?, subsecond: String?)
    case enumeration([Int: String])
    case flash
    case version(dotted: Bool)
    case latitude
    case longitude
    case altitude
    case direction(ref: String)
    case speed(ref: String)
    case gpsTime
    case distance
    case pixels
    case dpi
    case orientation
    case lensSpecification
    case components
    case bool
    case digitalSourceType
    /// IPTC 日期「20261001」，并上同组的时间字段「174208+0800」。
    case iptcDate(time: String)
    /// 不单独显示（已经并进别的行，例如纬度的 N/S）。
    case hidden
}

nonisolated struct FieldSpec: Sendable {
    var label: String
    var group: ExifGroup
    var format: FieldFormat = .text
}

/// 字段表：分组里每个字段的中文名、所属组和写法。没列出来的字段照样显示（用原字段名），一个都不漏。
nonisolated enum ExifFields {
    /// 分组字典 → 默认去哪个组（字典里没有单独登记的字段就放这里）。
    static let dictionaryGroups: [String: ExifGroup] = [
        "{TIFF}": .camera, "{Exif}": .exposure, "{ExifAux}": .camera, "{GPS}": .location, "{IPTC}": .description,
        "{JFIF}": .format, "{PNG}": .format, "{GIF}": .format, "{HEICS}": .format, "{WebP}": .format, "{AVIS}": .format,
        "{8BIM}": .format, "{DNG}": .format, "{CIFF}": .format, "{Raw}": .format, "{TGA}": .format, "{OpenEXR}": .format,
        "{MakerApple}": .maker, "{MakerCanon}": .maker, "{MakerNikon}": .maker, "{MakerFuji}": .maker,
        "{MakerOlympus}": .maker, "{MakerPentax}": .maker, "{MakerMinolta}": .maker,
        "ContentLightLevelInfo": .color, "MasteringDisplayColorVolume": .color,
    ]

    /// 分组字典的中文名（同一组里有几个字典时作小标题）。
    static let dictionaryTitles: [String: String] = [
        "{TIFF}": "TIFF", "{Exif}": "EXIF", "{ExifAux}": "EXIF 附加", "{GPS}": "GPS", "{IPTC}": "IPTC",
        "{JFIF}": "JFIF（JPEG）", "{PNG}": "PNG", "{GIF}": "GIF", "{HEICS}": "HEIC 图像序列", "{WebP}": "WebP", "{AVIS}": "AVIF 图像序列",
        "{8BIM}": "Photoshop（8BIM）", "{DNG}": "DNG", "{CIFF}": "CIFF（佳能 RAW）", "{Raw}": "RAW", "{TGA}": "TGA", "{OpenEXR}": "OpenEXR",
        "{MakerApple}": "Apple", "{MakerCanon}": "佳能 Canon", "{MakerNikon}": "尼康 Nikon", "{MakerFuji}": "富士 Fujifilm",
        "{MakerOlympus}": "奥林巴斯 Olympus", "{MakerPentax}": "宾得 Pentax", "{MakerMinolta}": "美能达 Minolta",
        "ContentLightLevelInfo": "HDR 亮度信息", "MasteringDisplayColorVolume": "HDR 母版显示器",
    ]

    static func spec(_ key: String, in dictionary: String?) -> FieldSpec? {
        guard let dictionary else { return topLevel[key] }
        return fields[dictionary]?[key]
    }

    // MARK: - 字段

    static let topLevel: [String: FieldSpec] = [
        "PixelWidth": FieldSpec(label: "宽度", group: .image, format: .pixels),
        "PixelHeight": FieldSpec(label: "高度", group: .image, format: .pixels),
        "DPIWidth": FieldSpec(label: "水平分辨率", group: .image, format: .dpi),
        "DPIHeight": FieldSpec(label: "垂直分辨率", group: .image, format: .dpi),
        "Depth": FieldSpec(label: "位深", group: .color, format: .integer(unit: "位")),
        "ColorModel": FieldSpec(label: "色彩模型", group: .color),
        "ProfileName": FieldSpec(label: "色彩描述文件", group: .color),
        "Orientation": FieldSpec(label: "方向", group: .image, format: .orientation),
        "HasAlpha": FieldSpec(label: "透明通道", group: .color, format: .bool),
        "IsFloat": FieldSpec(label: "浮点像素", group: .color, format: .bool),
        "IsIndexed": FieldSpec(label: "索引色", group: .color, format: .bool),
        "PrimaryImage": FieldSpec(label: "主图", group: .image, format: .bool),
        "NamedColorSpace": FieldSpec(label: "色彩空间", group: .color),
        "FileSize": FieldSpec(label: "大小", group: .file, format: .integer(unit: "字节")),
        "CanAnimate": FieldSpec(label: "可以播放动画", group: .format, format: .bool),
        "{FileContents}": FieldSpec(label: "文件内容", group: .format),
    ]

    static let orientations: [Int: String] = [
        1: "正常", 2: "水平翻转", 3: "旋转 180°", 4: "垂直翻转",
        5: "水平翻转后逆时针旋转 90°", 6: "顺时针旋转 90° 显示", 7: "水平翻转后顺时针旋转 90°", 8: "逆时针旋转 90° 显示",
    ]

    static let fields: [String: [String: FieldSpec]] = [
        "{TIFF}": [
            "Make": FieldSpec(label: "品牌", group: .camera),
            "Model": FieldSpec(label: "型号", group: .camera),
            "Software": FieldSpec(label: "软件", group: .camera),
            "HostComputer": FieldSpec(label: "主机", group: .camera),
            "DateTime": FieldSpec(label: "修改时间", group: .time, format: .exifDate(offset: "OffsetTime", subsecond: "SubsecTime")),
            "Artist": FieldSpec(label: "作者", group: .description),
            "Copyright": FieldSpec(label: "版权", group: .description),
            "ImageDescription": FieldSpec(label: "图片说明", group: .description),
            "DocumentName": FieldSpec(label: "文档名", group: .description),
            "Orientation": FieldSpec(label: "方向（TIFF）", group: .image, format: .orientation),
            "XResolution": FieldSpec(label: "水平分辨率（TIFF）", group: .image, format: .number(unit: nil)),
            "YResolution": FieldSpec(label: "垂直分辨率（TIFF）", group: .image, format: .number(unit: nil)),
            "ResolutionUnit": FieldSpec(label: "分辨率单位", group: .image, format: .enumeration([1: "无单位", 2: "英寸", 3: "厘米"])),
            "Compression": FieldSpec(label: "压缩方式", group: .format, format: .enumeration([1: "不压缩", 5: "LZW", 6: "JPEG（旧式）", 7: "JPEG", 8: "Deflate", 32773: "PackBits", 34892: "有损 JPEG（DNG）"])),
            "PhotometricInterpretation": FieldSpec(label: "像素表示", group: .format, format: .enumeration([0: "白为零", 1: "黑为零", 2: "RGB", 3: "调色板", 5: "CMYK", 6: "YCbCr", 8: "CIELab", 32803: "色彩滤镜阵列（CFA）", 34892: "线性 RAW"])),
            "TileWidth": FieldSpec(label: "分块宽度", group: .format, format: .integer(unit: "像素")),
            "TileLength": FieldSpec(label: "分块高度", group: .format, format: .integer(unit: "像素")),
            "TransferFunction": FieldSpec(label: "传递函数", group: .color),
            "WhitePoint": FieldSpec(label: "白点", group: .color),
            "PrimaryChromaticities": FieldSpec(label: "三原色色度", group: .color),
        ],
        "{Exif}": [
            "ExposureTime": FieldSpec(label: "快门", group: .exposure, format: .exposureTime),
            "FNumber": FieldSpec(label: "光圈", group: .exposure, format: .fNumber),
            "ISOSpeedRatings": FieldSpec(label: "ISO", group: .exposure, format: .iso),
            "FocalLength": FieldSpec(label: "焦距", group: .exposure, format: .focalLength),
            "FocalLenIn35mmFilm": FieldSpec(label: "等效焦距（35 mm）", group: .exposure, format: .number(unit: "mm")),
            "ExposureBiasValue": FieldSpec(label: "曝光补偿", group: .exposure, format: .exposureBias),
            "ExposureProgram": FieldSpec(label: "曝光程序", group: .exposure, format: .enumeration([0: "未定义", 1: "手动", 2: "程序自动", 3: "光圈优先", 4: "快门优先", 5: "创意程序（景深优先）", 6: "动作程序（快门优先）", 7: "人像", 8: "风景"])),
            "ExposureMode": FieldSpec(label: "曝光模式", group: .exposure, format: .enumeration([0: "自动", 1: "手动", 2: "自动包围"])),
            "MeteringMode": FieldSpec(label: "测光模式", group: .exposure, format: .enumeration([0: "未知", 1: "平均", 2: "中央重点", 3: "点测光", 4: "多点", 5: "多区（矩阵 / 评价）", 6: "局部", 255: "其他"])),
            "WhiteBalance": FieldSpec(label: "白平衡", group: .exposure, format: .enumeration([0: "自动", 1: "手动"])),
            "LightSource": FieldSpec(label: "光源", group: .exposure, format: .enumeration([0: "未知", 1: "日光", 2: "荧光灯", 3: "钨丝灯", 4: "闪光灯", 9: "晴天", 10: "阴天", 11: "阴影", 12: "日光色荧光灯", 13: "日白色荧光灯", 14: "冷白色荧光灯", 15: "白色荧光灯", 16: "暖白色荧光灯", 17: "标准光源 A", 18: "标准光源 B", 19: "标准光源 C", 20: "D55", 21: "D65", 22: "D75", 23: "D50", 24: "影棚钨丝灯", 255: "其他"])),
            "Flash": FieldSpec(label: "闪光灯", group: .exposure, format: .flash),
            "FlashEnergy": FieldSpec(label: "闪光灯能量", group: .exposure, format: .number(unit: "BCPS")),
            "ShutterSpeedValue": FieldSpec(label: "快门（APEX）", group: .exposure, format: .shutterAPEX),
            "ApertureValue": FieldSpec(label: "光圈（APEX）", group: .exposure, format: .apertureAPEX),
            "MaxApertureValue": FieldSpec(label: "最大光圈", group: .exposure, format: .apertureAPEX),
            "BrightnessValue": FieldSpec(label: "亮度值", group: .exposure, format: .brightness),
            "SubjectDistance": FieldSpec(label: "对焦距离", group: .exposure, format: .distance),
            "SubjectDistRange": FieldSpec(label: "对焦距离范围", group: .exposure, format: .enumeration([0: "未知", 1: "微距", 2: "近景", 3: "远景"])),
            "SubjectArea": FieldSpec(label: "主体区域", group: .exposure),
            "SubjectLocation": FieldSpec(label: "主体位置", group: .exposure),
            "SceneCaptureType": FieldSpec(label: "场景模式", group: .exposure, format: .enumeration([0: "标准", 1: "风景", 2: "人像", 3: "夜景"])),
            "SceneType": FieldSpec(label: "场景类型", group: .exposure, format: .enumeration([1: "直接拍摄"])),
            "SensingMethod": FieldSpec(label: "感光方式", group: .camera, format: .enumeration([1: "未定义", 2: "单芯片彩色区域传感器", 3: "双芯片彩色区域传感器", 4: "三芯片彩色区域传感器", 5: "彩色顺序区域传感器", 7: "三线性传感器", 8: "彩色顺序线性传感器"])),
            "FileSource": FieldSpec(label: "文件来源", group: .provenance, format: .enumeration([1: "胶片扫描（透射）", 2: "胶片扫描（反射）", 3: "数码相机"])),
            "CustomRendered": FieldSpec(label: "特殊处理", group: .exposure, format: .enumeration([0: "正常", 1: "特殊处理", 2: "HDR（不保留原图）", 3: "HDR", 4: "原图（HDR 的原片）", 6: "全景", 7: "人像 HDR", 8: "人像"])),
            "DigitalZoomRatio": FieldSpec(label: "数字变焦", group: .exposure, format: .number(unit: "×")),
            "GainControl": FieldSpec(label: "增益", group: .exposure, format: .enumeration([0: "无", 1: "低增益提升", 2: "高增益提升", 3: "低增益降低", 4: "高增益降低"])),
            "Contrast": FieldSpec(label: "对比度", group: .exposure, format: .enumeration([0: "标准", 1: "柔和", 2: "强"])),
            "Saturation": FieldSpec(label: "饱和度", group: .exposure, format: .enumeration([0: "标准", 1: "低", 2: "高"])),
            "Sharpness": FieldSpec(label: "锐度", group: .exposure, format: .enumeration([0: "标准", 1: "柔和", 2: "强"])),
            "ExposureIndex": FieldSpec(label: "曝光指数", group: .exposure, format: .number(unit: nil)),
            "SensitivityType": FieldSpec(label: "感光度类型", group: .exposure, format: .enumeration([0: "未知", 1: "标准输出灵敏度", 2: "推荐曝光指数", 3: "ISO 感光度", 4: "标准输出灵敏度和推荐曝光指数", 5: "标准输出灵敏度和 ISO 感光度", 6: "推荐曝光指数和 ISO 感光度", 7: "三者都有"])),
            "StandardOutputSensitivity": FieldSpec(label: "标准输出灵敏度", group: .exposure, format: .integer(unit: nil)),
            "RecommendedExposureIndex": FieldSpec(label: "推荐曝光指数", group: .exposure, format: .integer(unit: nil)),
            "ISOSpeed": FieldSpec(label: "ISO 感光度", group: .exposure, format: .integer(unit: nil)),
            "SpectralSensitivity": FieldSpec(label: "光谱灵敏度", group: .exposure),
            "CompositeImage": FieldSpec(label: "合成图像", group: .exposure, format: .enumeration([0: "未知", 1: "不是合成图像", 2: "合成图像", 3: "拍摄时合成的图像"])),
            "Temperature": FieldSpec(label: "温度", group: .exposure, format: .number(unit: "℃")),
            "Humidity": FieldSpec(label: "湿度", group: .exposure, format: .number(unit: "%")),
            "Pressure": FieldSpec(label: "气压", group: .exposure, format: .number(unit: "hPa")),
            "WaterDepth": FieldSpec(label: "水深", group: .exposure, format: .number(unit: "米")),
            "Acceleration": FieldSpec(label: "加速度", group: .exposure, format: .number(unit: "mGal")),
            "CameraElevationAngle": FieldSpec(label: "相机仰角", group: .exposure, format: .number(unit: "°")),
            "DateTimeOriginal": FieldSpec(label: "拍摄时间", group: .time, format: .exifDate(offset: "OffsetTimeOriginal", subsecond: "SubsecTimeOriginal")),
            "DateTimeDigitized": FieldSpec(label: "数字化时间", group: .time, format: .exifDate(offset: "OffsetTimeDigitized", subsecond: "SubsecTimeDigitized")),
            "OffsetTime": FieldSpec(label: "修改时间的时区", group: .time),
            "OffsetTimeOriginal": FieldSpec(label: "拍摄时间的时区", group: .time),
            "OffsetTimeDigitized": FieldSpec(label: "数字化时间的时区", group: .time),
            "SubsecTime": FieldSpec(label: "修改时间的亚秒", group: .time),
            "SubsecTimeOriginal": FieldSpec(label: "拍摄时间的亚秒", group: .time),
            "SubsecTimeDigitized": FieldSpec(label: "数字化时间的亚秒", group: .time),
            "LensMake": FieldSpec(label: "镜头品牌", group: .camera),
            "LensModel": FieldSpec(label: "镜头型号", group: .camera),
            "LensSerialNumber": FieldSpec(label: "镜头序列号", group: .camera),
            "LensSpecification": FieldSpec(label: "镜头规格", group: .camera, format: .lensSpecification),
            "BodySerialNumber": FieldSpec(label: "机身序列号", group: .camera),
            "CameraOwnerName": FieldSpec(label: "相机所有者", group: .camera),
            "FocalPlaneXResolution": FieldSpec(label: "焦平面水平分辨率", group: .camera, format: .number(unit: nil)),
            "FocalPlaneYResolution": FieldSpec(label: "焦平面垂直分辨率", group: .camera, format: .number(unit: nil)),
            "FocalPlaneResolutionUnit": FieldSpec(label: "焦平面分辨率单位", group: .camera, format: .enumeration([1: "无单位", 2: "英寸", 3: "厘米", 4: "毫米", 5: "微米"])),
            "CFAPattern": FieldSpec(label: "色彩滤镜排列", group: .camera),
            "ImageUniqueID": FieldSpec(label: "图像唯一编号", group: .file),
            "UserComment": FieldSpec(label: "用户注释", group: .description),
            "MakerNote": FieldSpec(label: "厂商信息原始数据", group: .maker),
            "ExifVersion": FieldSpec(label: "EXIF 版本", group: .format, format: .version(dotted: false)),
            "FlashPixVersion": FieldSpec(label: "FlashPix 版本", group: .format, format: .version(dotted: false)),
            "ColorSpace": FieldSpec(label: "色彩空间（EXIF）", group: .color, format: .enumeration([1: "sRGB", 2: "Adobe RGB", 65535: "未校准"])),
            "Gamma": FieldSpec(label: "伽马", group: .color, format: .number(unit: nil)),
            "PixelXDimension": FieldSpec(label: "有效宽度", group: .image, format: .pixels),
            "PixelYDimension": FieldSpec(label: "有效高度", group: .image, format: .pixels),
            "ComponentsConfiguration": FieldSpec(label: "像素分量", group: .format, format: .components),
            "CompressedBitsPerPixel": FieldSpec(label: "每像素压缩位数", group: .format, format: .number(unit: nil)),
            "RelatedSoundFile": FieldSpec(label: "关联的声音文件", group: .file),
            "DeviceSettingDescription": FieldSpec(label: "设备设置说明", group: .camera),
        ],
        "{ExifAux}": [
            "LensInfo": FieldSpec(label: "镜头规格", group: .camera, format: .lensSpecification),
            "LensModel": FieldSpec(label: "镜头型号", group: .camera),
            "LensID": FieldSpec(label: "镜头编号", group: .camera),
            "LensSerialNumber": FieldSpec(label: "镜头序列号", group: .camera),
            "SerialNumber": FieldSpec(label: "机身序列号", group: .camera),
            "ImageNumber": FieldSpec(label: "图像编号", group: .camera),
            "FlashCompensation": FieldSpec(label: "闪光补偿", group: .exposure, format: .exposureBias),
            "OwnerName": FieldSpec(label: "相机所有者", group: .camera),
            "Firmware": FieldSpec(label: "固件版本", group: .camera),
        ],
        "{GPS}": [
            "Latitude": FieldSpec(label: "纬度", group: .location, format: .latitude),
            "Longitude": FieldSpec(label: "经度", group: .location, format: .longitude),
            "LatitudeRef": FieldSpec(label: "纬度方向", group: .location, format: .hidden),
            "LongitudeRef": FieldSpec(label: "经度方向", group: .location, format: .hidden),
            "Altitude": FieldSpec(label: "海拔", group: .location, format: .altitude),
            "AltitudeRef": FieldSpec(label: "海拔参考", group: .location, format: .hidden),
            "ImgDirection": FieldSpec(label: "拍摄方向", group: .location, format: .direction(ref: "ImgDirectionRef")),
            "ImgDirectionRef": FieldSpec(label: "拍摄方向参考", group: .location, format: .hidden),
            "Speed": FieldSpec(label: "移动速度", group: .location, format: .speed(ref: "SpeedRef")),
            "SpeedRef": FieldSpec(label: "速度单位", group: .location, format: .hidden),
            "Track": FieldSpec(label: "移动方向", group: .location, format: .direction(ref: "TrackRef")),
            "TrackRef": FieldSpec(label: "移动方向参考", group: .location, format: .hidden),
            "DestBearing": FieldSpec(label: "目的地方位", group: .location, format: .direction(ref: "DestBearingRef")),
            "DestBearingRef": FieldSpec(label: "目的地方位参考", group: .location, format: .hidden),
            "DestLatitude": FieldSpec(label: "目的地纬度", group: .location, format: .number(unit: "°")),
            "DestLongitude": FieldSpec(label: "目的地经度", group: .location, format: .number(unit: "°")),
            "DestDistance": FieldSpec(label: "目的地距离", group: .location, format: .number(unit: nil)),
            "HPositioningError": FieldSpec(label: "水平定位误差", group: .location, format: .number(unit: "米")),
            "TimeStamp": FieldSpec(label: "GPS 时间", group: .location, format: .gpsTime),
            "DateStamp": FieldSpec(label: "GPS 日期", group: .location, format: .hidden),
            "Satellites": FieldSpec(label: "卫星", group: .location),
            "Status": FieldSpec(label: "定位状态", group: .location),
            "MeasureMode": FieldSpec(label: "测量模式", group: .location),
            "DOP": FieldSpec(label: "精度因子", group: .location, format: .number(unit: nil)),
            "MapDatum": FieldSpec(label: "坐标系", group: .location),
            "ProcessingMethod": FieldSpec(label: "定位方式", group: .location),
            "AreaInformation": FieldSpec(label: "区域信息", group: .location),
            "Differential": FieldSpec(label: "差分校正", group: .location, format: .enumeration([0: "未校正", 1: "已校正"])),
            "Version": FieldSpec(label: "GPS 版本", group: .format, format: .version(dotted: true)),
        ],
        "{IPTC}": [
            "ObjectName": FieldSpec(label: "标题", group: .description),
            "Headline": FieldSpec(label: "标题行", group: .description),
            "Caption/Abstract": FieldSpec(label: "说明", group: .description),
            "Keywords": FieldSpec(label: "关键词", group: .description),
            "Byline": FieldSpec(label: "作者", group: .description),
            "BylineTitle": FieldSpec(label: "作者职位", group: .description),
            "Credit": FieldSpec(label: "署名", group: .description),
            "Source": FieldSpec(label: "来源", group: .description),
            "CopyrightNotice": FieldSpec(label: "版权", group: .description),
            "RightsUsageTerms": FieldSpec(label: "使用条款", group: .description),
            "Contact": FieldSpec(label: "联系方式", group: .description),
            "CreatorContactInfo": FieldSpec(label: "作者联系信息", group: .description),
            "Writer/Editor": FieldSpec(label: "撰稿", group: .description),
            "City": FieldSpec(label: "城市", group: .description),
            "SubLocation": FieldSpec(label: "地点", group: .description),
            "Province/State": FieldSpec(label: "省 / 州", group: .description),
            "Country/PrimaryLocationName": FieldSpec(label: "国家或地区", group: .description),
            "Country/PrimaryLocationCode": FieldSpec(label: "国家代码", group: .description),
            "DateCreated": FieldSpec(label: "创建时间（IPTC）", group: .time, format: .iptcDate(time: "TimeCreated")),
            "TimeCreated": FieldSpec(label: "创建时间（IPTC）", group: .time, format: .hidden),
            "DigitalCreationDate": FieldSpec(label: "数字化时间（IPTC）", group: .time, format: .iptcDate(time: "DigitalCreationTime")),
            "DigitalCreationTime": FieldSpec(label: "数字化时间（IPTC）", group: .time, format: .hidden),
            "OriginatingProgram": FieldSpec(label: "生成程序", group: .description),
            "ProgramVersion": FieldSpec(label: "程序版本", group: .description),
            "SpecialInstructions": FieldSpec(label: "特别说明", group: .description),
            "Category": FieldSpec(label: "分类", group: .description),
            "SupplementalCategory": FieldSpec(label: "补充分类", group: .description),
            "Urgency": FieldSpec(label: "紧急程度", group: .description),
            "StarRating": FieldSpec(label: "评分", group: .description),
            "ImageOrientation": FieldSpec(label: "版面方向", group: .description),
            "LanguageIdentifier": FieldSpec(label: "语言", group: .description),
            "Scene": FieldSpec(label: "场景", group: .description),
            "DigitalSourceType": FieldSpec(label: "来源类型", group: .provenance, format: .digitalSourceType),
            "AISystemUsed": FieldSpec(label: "使用的 AI 系统", group: .provenance),
            "AISystemVersionUsed": FieldSpec(label: "AI 系统版本", group: .provenance),
            "AIPromptInformation": FieldSpec(label: "AI 提示词", group: .provenance),
            "AIPromptWriterName": FieldSpec(label: "提示词作者", group: .provenance),
        ],
        "{JFIF}": [
            "JFIFVersion": FieldSpec(label: "JFIF 版本", group: .format, format: .version(dotted: false)),
            "DensityUnit": FieldSpec(label: "密度单位", group: .format, format: .enumeration([0: "无单位（只表示宽高比）", 1: "英寸", 2: "厘米"])),
            "XDensity": FieldSpec(label: "水平密度", group: .format, format: .integer(unit: nil)),
            "YDensity": FieldSpec(label: "垂直密度", group: .format, format: .integer(unit: nil)),
            "IsProgressive": FieldSpec(label: "渐进式", group: .format, format: .bool),
        ],
        "{PNG}": [
            "Author": FieldSpec(label: "作者", group: .description),
            "Title": FieldSpec(label: "标题", group: .description),
            "Description": FieldSpec(label: "说明", group: .description),
            "Copyright": FieldSpec(label: "版权", group: .description),
            "Comment": FieldSpec(label: "注释", group: .description),
            "Software": FieldSpec(label: "软件", group: .camera),
            "CreationTime": FieldSpec(label: "创建时间（PNG）", group: .time),
            "ModificationTime": FieldSpec(label: "修改时间（PNG）", group: .time),
            "Gamma": FieldSpec(label: "伽马", group: .color, format: .number(unit: nil)),
            "Chromaticities": FieldSpec(label: "色度", group: .color),
            "sRGBIntent": FieldSpec(label: "渲染意图", group: .color, format: .enumeration([0: "感知", 1: "相对色度", 2: "饱和度", 3: "绝对色度"])),
            "InterlaceType": FieldSpec(label: "交错", group: .format, format: .enumeration([0: "无", 1: "Adam7"])),
            "XPixelsPerMeter": FieldSpec(label: "每米水平像素", group: .format, format: .integer(unit: nil)),
            "YPixelsPerMeter": FieldSpec(label: "每米垂直像素", group: .format, format: .integer(unit: nil)),
            "LoopCount": FieldSpec(label: "循环次数", group: .format, format: .integer(unit: nil)),
            "DelayTime": FieldSpec(label: "帧间隔", group: .format, format: .number(unit: "秒")),
        ],
        "{GIF}": [
            "LoopCount": FieldSpec(label: "循环次数（0 为无限）", group: .format, format: .integer(unit: nil)),
            "DelayTime": FieldSpec(label: "帧间隔", group: .format, format: .number(unit: "秒")),
            "UnclampedDelayTime": FieldSpec(label: "原始帧间隔", group: .format, format: .number(unit: "秒")),
            "HasGlobalColorMap": FieldSpec(label: "全局调色板", group: .format, format: .bool),
            "CanvasPixelWidth": FieldSpec(label: "画布宽度", group: .format, format: .pixels),
            "CanvasPixelHeight": FieldSpec(label: "画布高度", group: .format, format: .pixels),
        ],
        "{DNG}": [
            "DNGVersion": FieldSpec(label: "DNG 版本", group: .format, format: .version(dotted: true)),
            "DNGBackwardVersion": FieldSpec(label: "兼容的 DNG 版本", group: .format, format: .version(dotted: true)),
            "UniqueCameraModel": FieldSpec(label: "相机型号（唯一名）", group: .camera),
            "LocalizedCameraModel": FieldSpec(label: "相机型号（本地化）", group: .camera),
            "CameraSerialNumber": FieldSpec(label: "机身序列号", group: .camera),
            "LensInfo": FieldSpec(label: "镜头规格", group: .camera, format: .lensSpecification),
            "OriginalRawFileName": FieldSpec(label: "原始 RAW 文件名", group: .file),
            "BaselineExposure": FieldSpec(label: "基准曝光", group: .format, format: .exposureBias),
            "AsShotNeutral": FieldSpec(label: "拍摄时的中性色", group: .format),
            "AsShotWhiteXY": FieldSpec(label: "拍摄时的白点", group: .format),
            "CalibrationIlluminant1": FieldSpec(label: "校准光源 1", group: .format),
            "CalibrationIlluminant2": FieldSpec(label: "校准光源 2", group: .format),
            "ColorMatrix1": FieldSpec(label: "色彩矩阵 1", group: .format),
            "ColorMatrix2": FieldSpec(label: "色彩矩阵 2", group: .format),
        ],
        "{8BIM}": [
            "LayerNames": FieldSpec(label: "图层名", group: .format),
            "Version": FieldSpec(label: "版本", group: .format),
        ],
        "{MakerApple}": [
            "1": FieldSpec(label: "厂商信息版本", group: .maker),
            "3": FieldSpec(label: "设备运行时间", group: .maker),
            "4": FieldSpec(label: "自动曝光已稳定", group: .maker, format: .bool),
            "5": FieldSpec(label: "自动曝光目标", group: .maker),
            "6": FieldSpec(label: "自动曝光平均值", group: .maker),
            "7": FieldSpec(label: "自动对焦已稳定", group: .maker, format: .bool),
            "8": FieldSpec(label: "加速度（拍摄时手机的姿态）", group: .maker),
            "10": FieldSpec(label: "HDR 类型", group: .maker, format: .enumeration([3: "HDR 照片", 4: "HDR 的原片"])),
            "11": FieldSpec(label: "连拍编号", group: .maker),
            "12": FieldSpec(label: "对焦距离范围", group: .maker),
            "15": FieldSpec(label: "光学防抖模式", group: .maker),
            "17": FieldSpec(label: "实况照片配对编号", group: .maker),
            "20": FieldSpec(label: "拍摄类型", group: .maker, format: .enumeration([1: "ProRAW", 2: "人像", 10: "照片", 11: "手动对焦", 12: "场景"])),
            "21": FieldSpec(label: "图像编号", group: .maker),
            "23": FieldSpec(label: "实况照片视频位置", group: .maker),
            "32": FieldSpec(label: "拍摄请求编号", group: .maker),
            "33": FieldSpec(label: "HDR 余量", group: .maker, format: .number(unit: nil)),
            "39": FieldSpec(label: "信噪比", group: .maker, format: .number(unit: nil)),
            "43": FieldSpec(label: "照片编号", group: .maker),
            "45": FieldSpec(label: "色温", group: .maker, format: .integer(unit: "K")),
            "46": FieldSpec(label: "摄像头", group: .maker, format: .enumeration([0: "后置广角", 1: "后置", 6: "前置"])),
            "47": FieldSpec(label: "对焦位置", group: .maker),
            "48": FieldSpec(label: "HDR 增益", group: .maker, format: .number(unit: nil)),
        ],
        "ContentLightLevelInfo": [
            "MaxContentLightLevel": FieldSpec(label: "最大亮度", group: .color, format: .integer(unit: "尼特")),
            "MaxPicAverageLightLevel": FieldSpec(label: "最大平均亮度", group: .color, format: .integer(unit: "尼特")),
        ],
    ]

    // MARK: - 来源类型（IPTC Digital Source Type）

    static let digitalSourceTypes: [String: String] = [
        "digitalCapture": "相机拍摄",
        "computationalCapture": "计算摄影拍摄",
        "negativeFilm": "胶片扫描（负片）",
        "positiveFilm": "胶片扫描（正片）",
        "print": "印刷品扫描",
        "humanEdits": "人工编辑",
        "minorHumanEdits": "少量人工编辑",
        "compositeCapture": "多张拍摄合成",
        "algorithmicallyEnhanced": "算法增强",
        "dataDrivenMedia": "数据生成",
        "digitalArt": "数字创作",
        "digitalCreation": "数字创作",
        "virtualRecording": "虚拟录制",
        "compositeSynthetic": "合成（含生成内容）",
        "composite": "合成",
        "screenCapture": "屏幕截图",
        "trainedAlgorithmicMedia": "AI 生成",
        "compositeWithTrainedAlgorithmicMedia": "含 AI 生成内容的合成",
        "algorithmicMedia": "算法生成（非 AI）",
    ]

    /// URI 或代码 →「AI 生成」；认不出返回 nil。
    static func digitalSourceTypeName(_ value: String) -> String? {
        let code = value.trimmingCharacters(in: .whitespaces).split(separator: "/").last.map(String.init) ?? value
        return digitalSourceTypes[code]
    }

    static func isAIGenerated(_ value: String) -> Bool {
        let code = value.split(separator: "/").last.map(String.init) ?? value
        return code == "trainedAlgorithmicMedia" || code == "compositeWithTrainedAlgorithmicMedia"
    }

    // MARK: - C2PA 词汇

    static let c2paActions: [String: String] = [
        "c2pa.created": "创建", "c2pa.opened": "打开素材", "c2pa.edited": "编辑", "c2pa.edited.metadata": "编辑元数据",
        "c2pa.color_adjustments": "调色", "c2pa.cropped": "裁剪", "c2pa.resized": "调整尺寸", "c2pa.drawing": "绘制",
        "c2pa.filtered": "滤镜", "c2pa.converted": "转换格式", "c2pa.placed": "置入素材", "c2pa.removed": "移除内容",
        "c2pa.repackaged": "重新封装", "c2pa.transcoded": "转码", "c2pa.orientation": "旋转", "c2pa.published": "发布",
        "c2pa.unknown": "未知操作", "c2pa.watermarked": "加水印", "c2pa.redacted": "涂改", "c2pa.produced": "制作",
        "c2pa.translated": "翻译", "c2pa.dubbed": "配音", "c2pa.versioned": "新版本", "c2pa.managed": "管理",
        "c2pa.enhanced": "增强", "c2pa.watermarked.bound": "加绑定水印", "c2pa.watermarked.unbound": "加水印",
    ]

    static let c2paAssertions: [String: String] = [
        "c2pa.actions": "操作记录", "c2pa.actions.v2": "操作记录",
        "c2pa.hash.data": "内容哈希", "c2pa.hash.bmff": "内容哈希（媒体格式）", "c2pa.hash.bmff.v2": "内容哈希（媒体格式）",
        "c2pa.hash.bmff.v3": "内容哈希（媒体格式）", "c2pa.hash.boxes": "内容哈希（分块）", "c2pa.hash.collection.data": "内容哈希（集合）",
        "c2pa.ingredient": "原始素材", "c2pa.ingredient.v2": "原始素材", "c2pa.ingredient.v3": "原始素材",
        "stds.schema-org.CreativeWork": "作品信息", "stds.exif": "EXIF（凭证内）", "stds.iptc": "IPTC（凭证内）",
        "stds.iptc.photo-metadata": "IPTC（凭证内）", "c2pa.training-mining": "训练与数据挖掘许可",
        "cawg.training-mining": "训练与数据挖掘许可", "cawg.identity": "身份声明", "c2pa.soft-binding": "软绑定（水印、指纹）",
        "c2pa.metadata": "元数据", "c2pa.cloud-data": "云端数据", "c2pa.depthmap.GDepth": "深度图", "cawg.metadata": "元数据",
        "c2pa.time-stamp": "时间戳", "c2pa.certificate-status": "证书状态", "c2pa.asset-ref": "素材引用", "c2pa.asset-type": "素材类型",
        "c2pa.embedded-data": "嵌入数据", "c2pa.icon": "图标",
    ]

    /// 断言的中文名：先去掉编号（__1），缩略图按前缀认。
    static func c2paAssertionName(_ label: String) -> String {
        let base = label.components(separatedBy: "__").first ?? label
        if base.hasPrefix("c2pa.thumbnail.claim") { return "签名时的缩略图" }
        if base.hasPrefix("c2pa.thumbnail.ingredient") { return "素材的缩略图" }
        return c2paAssertions[base] ?? c2paAssertions[base.components(separatedBy: ".").dropLast().joined(separator: ".")] ?? label
    }

    static let ingredientRelationships: [String: String] = [
        "parentOf": "原图", "componentOf": "组成部分", "inputTo": "输入",
    ]

    // MARK: - XMP 命名空间

    static let xmpNamespaces: [String: String] = [
        "http://ns.adobe.com/xap/1.0/": "基本信息",
        "http://purl.org/dc/elements/1.1/": "描述（Dublin Core）",
        "http://ns.adobe.com/photoshop/1.0/": "Photoshop",
        "http://ns.adobe.com/camera-raw-settings/1.0/": "Lightroom / Camera Raw 修图参数",
        "http://ns.adobe.com/xap/1.0/mm/": "版本历史（xmpMM）",
        "http://ns.adobe.com/xap/1.0/rights/": "版权（xmpRights）",
        "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/": "IPTC 核心",
        "http://iptc.org/std/Iptc4xmpExt/2008-02-29/": "IPTC 扩展",
        "http://ns.google.com/photos/1.0/camera/": "Google 动态照片",
        "http://ns.google.com/photos/1.0/container/": "Google 容器",
        "http://ns.adobe.com/hdr-gain-map/1.0/": "HDR 增益图",
        "http://ns.apple.com/HDRGainMap/1.0/": "Apple HDR 增益图",
        "http://ns.apple.com/ImageIO/1.0/": "ImageIO",
        "http://purl.org/dc/terms/": "DC 术语",
        "http://ns.useplus.org/ldf/xmp/1.0/": "PLUS 授权",
        "http://ns.adobe.com/xmp/1.0/DynamicMedia/": "动态媒体",
        "http://ns.adobe.com/lightroom/1.0/": "Lightroom",
        "http://ns.adobe.com/xap/1.0/bj/": "基本作业",
        "http://ns.adobe.com/pdf/1.3/": "PDF",
        "http://ns.microsoft.com/photo/1.0/": "Windows 照片",
        "http://ns.adobe.com/xmp/1.0/Mobile/": "移动设备",
        "http://ns.apple.com/adjustment-settings/1.0/": "Apple 调整",
        "http://ns.apple.com/faceinfo/1.0/": "Apple 人脸信息",
    ]

    /// 和 EXIF / TIFF 分组重复的 XMP 命名空间（系统把 EXIF 也换成 XMP 形式给出来），不再列。
    static let duplicatedXMPNamespaces: Set<String> = [
        "http://ns.adobe.com/exif/1.0/",
        "http://cipa.jp/exif/1.0/",
        "http://ns.adobe.com/tiff/1.0/",
        "http://ns.adobe.com/exif/1.0/aux/",
    ]

    static let xmpLabels: [String: String] = [
        "xmp:CreatorTool": "创建工具", "xmp:CreateDate": "创建时间", "xmp:ModifyDate": "修改时间", "xmp:MetadataDate": "元数据修改时间",
        "xmp:Rating": "评分", "xmp:Label": "标签", "xmp:Nickname": "昵称",
        "dc:title": "标题", "dc:description": "说明", "dc:creator": "作者", "dc:rights": "版权", "dc:subject": "关键词", "dc:format": "格式",
        "photoshop:DateCreated": "创建日期", "photoshop:Credit": "署名", "photoshop:Source": "来源", "photoshop:ColorMode": "色彩模式",
        "photoshop:ICCProfile": "色彩描述文件", "photoshop:History": "历史", "photoshop:Headline": "标题行", "photoshop:City": "城市",
        "photoshop:Country": "国家或地区", "photoshop:State": "省 / 州", "photoshop:AuthorsPosition": "作者职位",
        "xmpMM:DocumentID": "文档编号", "xmpMM:InstanceID": "实例编号", "xmpMM:OriginalDocumentID": "原始文档编号",
        "xmpMM:History": "编辑历史", "xmpMM:DerivedFrom": "派生自", "xmpMM:Ingredients": "素材",
        "xmpRights:Marked": "受版权保护", "xmpRights:WebStatement": "版权声明网址", "xmpRights:UsageTerms": "使用条款",
        "Iptc4xmpExt:DigitalSourceType": "来源类型", "Iptc4xmpExt:AISystemUsed": "使用的 AI 系统",
        "Iptc4xmpExt:AISystemVersionUsed": "AI 系统版本", "Iptc4xmpExt:AIPromptInformation": "AI 提示词",
        "dcterms:provenance": "内容凭证位置",
        "GCamera:MotionPhoto": "动态照片", "GCamera:MotionPhotoVersion": "动态照片版本",
        "GCamera:MotionPhotoPresentationTimestampUs": "动态照片封面时间点",
        "hdrgm:Version": "版本", "hdrgm:GainMapMin": "增益最小值", "hdrgm:GainMapMax": "增益最大值",
        "hdrgm:HDRCapacityMin": "HDR 容量下限", "hdrgm:HDRCapacityMax": "HDR 容量上限",
        "HDRGainMap:HDRGainMapVersion": "版本", "HDRGainMap:HDRGainMapHeadroom": "HDR 余量",
    ]

    /// 归到「来源」组的 XMP 字段（其余按命名空间分在 XMP 组里）。
    static let provenanceXMP: Set<String> = [
        "Iptc4xmpExt:DigitalSourceType", "Iptc4xmpExt:AISystemUsed", "Iptc4xmpExt:AISystemVersionUsed",
        "Iptc4xmpExt:AIPromptInformation", "Iptc4xmpExt:AIPromptWriterName", "dcterms:provenance",
    ]

    /// 附带图像的类型。
    static let auxiliaryNames: [String: String] = [
        "kCGImageAuxiliaryDataTypeDepth": "深度图",
        "kCGImageAuxiliaryDataTypeDisparity": "视差图",
        "kCGImageAuxiliaryDataTypePortraitEffectsMatte": "人像遮罩",
        "kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte": "皮肤遮罩",
        "kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte": "头发遮罩",
        "kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte": "牙齿遮罩",
        "kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte": "眼镜遮罩",
        "kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte": "天空遮罩",
        "kCGImageAuxiliaryDataTypeHDRGainMap": "HDR 增益图（Apple）",
        "kCGImageAuxiliaryDataTypeISOGainMap": "HDR 增益图（ISO 标准）",
    ]

    static func auxiliaryName(_ type: String) -> String {
        auxiliaryNames[type] ?? auxiliaryNames["kCGImageAuxiliaryDataType" + type] ?? type
    }
}
