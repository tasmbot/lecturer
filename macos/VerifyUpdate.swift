// Verification needs only the public key. Unlike sign_update --verify, this
// never opens Keychain or asks for access to private signing material.
import CryptoKit
import Foundation

do {
    let args = CommandLine.arguments
    guard args.count == 4,
          let publicKey = Data(base64Encoded: args[2]),
          let signature = Data(base64Encoded: args[3]) else {
        throw NSError(domain: "LecturerUpdate", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Usage: verify-update archive public-key signature"])
    }
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
    let archive = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
    guard key.isValidSignature(signature, for: archive) else {
        throw NSError(domain: "LecturerUpdate", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Invalid update signature"])
    }
    print("Update signature verified")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
