import CryptoKit
import Foundation
import Security
import SwiftASN1
import X509

struct Identity {
  let identity: sec_identity_t
  let pin: Data
  private static let tag = Data("org.fadcam.cast.receiver.identity.v1".utf8)
  static func open() throws -> Self {
    // A new sandbox container means a new install. An orphaned keychain identity must not be silently reused.
    let defaults = UserDefaults.standard
    let generation = defaults.string(forKey: "cast.identity.generation") ?? UUID().uuidString
    let tag = Self.tag + Data(generation.utf8)
    var query: [CFString: Any] = [
      kSecClass: kSecClassKey, kSecAttrApplicationTag: tag,
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecReturnRef: true,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    let key: SecKey
    if status == errSecSuccess, let item {
      key = item as! SecKey
    } else if status == errSecItemNotFound {
      query = [
        kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
        kSecPrivateKeyAttrs: [
          kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag, kSecAttrIsExtractable: false,
          kSecAttrSynchronizable: false,
          kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ] as [CFString: Any],
      ]
      guard let generated = SecKeyCreateRandomKey(query as CFDictionary, nil) else {
        throw CastError.unavailable
      }
      key = generated
      defaults.set(generation, forKey: "cast.identity.generation")
    } else {
      throw CastError.unavailable
    }
    let signer = try Certificate.PrivateKey(key)
    let name = try DistinguishedName { CommonName("FadCast Receiver") }
    let now = Date()
    let cert = try Certificate(
      version: .v3, serialNumber: .init(), publicKey: signer.publicKey,
      notValidBefore: now.addingTimeInterval(-300),
      notValidAfter: now.addingTimeInterval(86400 * 7), issuer: name, subject: name,
      signatureAlgorithm: .ecdsaWithSHA256, extensions: .init(), issuerPrivateKey: signer)
    let sec = try SecCertificate.makeWithCertificate(cert)
    var ident: SecIdentity?
    guard SecIdentityCreateWithCertificate(nil, sec, &ident) == errSecSuccess, let ident,
      let wrapped = sec_identity_create(ident)
    else { throw CastError.unavailable }
    return Self(identity: wrapped, pin: try hash(cert))
  }
  static func hash(_ cert: Certificate) throws -> Data {
    var serializer = DER.Serializer()
    try serializer.serialize(cert.publicKey)
    return Data(SHA256.hash(data: serializer.serializedBytes))
  }
  static func verify(_ trust: SecTrust, pin: Data) -> Bool {
    do {
      // Never allow path construction to contact AIA/OCSP services.
      guard SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count == 1
      else { return false }
      let cert = try Certificate(chain[0])
      let now = Date()
      guard cert.subject == cert.issuer, cert.notValidBefore <= now, now < cert.notValidAfter,
        cert.signatureAlgorithm == .ecdsaWithSHA256, P256.Signing.PublicKey(cert.publicKey) != nil,
        cert.publicKey.isValidSignature(cert.signature, for: cert)
      else { return false }
      return try hash(cert) == pin
    } catch { return false }
  }
}
