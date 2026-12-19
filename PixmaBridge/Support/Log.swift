import Foundation
import os

nonisolated enum Log {
    private static let logger = Logger(subsystem: "ch.zoziapps.PixmaBridge", category: "bridge")

    /// Mirrors log lines to stderr; set once at launch for command line runs.
    nonisolated(unsafe) static var echo = false

    static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        if echo { FileHandle.standardError.write(Data((message + "\n").utf8)) }
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        if echo { FileHandle.standardError.write(Data(("error: " + message + "\n").utf8)) }
    }
}
