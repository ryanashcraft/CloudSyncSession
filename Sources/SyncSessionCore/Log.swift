import Logging

enum Log<Backend: SessionBackend> {
    static var session: Logger {
        Logger(label: "\(Backend.logSubsystem).Session")
    }
}
