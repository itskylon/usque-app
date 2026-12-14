import Foundation

// No writes to the user's profile. Print only schema checks, never account or network values.
@main struct Smoke {
    static func main() async throws {
        let path = CommandLine.arguments[1]
        let engine = Engine(socketPath: path)
        let snapshot = try await engine.call(10).message(11)
        let caps = try await engine.call(24).message(15)
        let list = try await engine.call(11, Wire().setting(1, 1)).message(12)
        guard let list, let caps, let snapshot, snapshot.int(1) > 0,
              let profile = list.messages(1).first(where: { $0.string(1) == list.string(2) }),
              profile.has(15), profile.has(13) else { throw EngineError.invalidResponse }
        print("PASS status, capabilities, active account, frontends, proxy. Settings supported:", caps.int(25) == 1)
        print("Shared network:", list.has(4), "Identity metadata:", list.has(3))
    }
}
