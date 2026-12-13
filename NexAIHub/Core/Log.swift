import os.log

/// os.Logger wrapper. Rule: never log the token.
enum Log {
    static let app = Logger(subsystem: "com.diam0ndnex.nexaihub", category: "app")
    static let network = Logger(subsystem: "com.diam0ndnex.nexaihub", category: "network")
    static let ui = Logger(subsystem: "com.diam0ndnex.nexaihub", category: "ui")
}