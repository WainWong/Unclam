import Foundation
import os

/// Unified zero-disk system logging (`log show --predicate 'subsystem == "com.unclam.app"'`).
public enum UnclamLogger {
    public static let subsystem = "com.unclam.app"
    public static let events = Logger(subsystem: subsystem, category: "events")
    public static let coordinator = Logger(subsystem: subsystem, category: "coordinator")
    public static let hardware = Logger(subsystem: subsystem, category: "hardware")
}
