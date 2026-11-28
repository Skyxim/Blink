import OSLog

/// Blink 统一日志入口，按模块划分 category。
public enum BlinkLog {
    private static let subsystem = "dev.blink.app"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let capture = Logger(subsystem: subsystem, category: "capture")
    public static let canvas = Logger(subsystem: subsystem, category: "canvas")
    public static let redaction = Logger(subsystem: subsystem, category: "redaction")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
}
