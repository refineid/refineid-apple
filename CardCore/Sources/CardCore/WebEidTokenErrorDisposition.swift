// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoTokenKit
import Foundation
import Security

/// Maps `SecKeyCreateSignature` / CryptoTokenKit failures into Web eID
/// dispositions.
public enum WebEidTokenErrorDisposition: Equatable, Sendable {
  case fallbackToApp
  case nativeFatal
  case userCancelled

  /// Classifies a Security or CryptoTokenKit error pair `(domain, code)`.
  public static func classify(domain: String, code: Int) -> Self {
    if domain == NSOSStatusErrorDomain {
      switch OSStatus(code) {
      case errSecUserCanceled, errSecAuthFailed:
        return .userCancelled

      case errSecItemNotFound:
        return .fallbackToApp

      default:
        return .nativeFatal
      }
    }
    if domain == TKError.errorDomain {
      switch code {
      case TKError.Code.canceledByUser.rawValue, TKError.Code.authenticationFailed.rawValue:
        return .userCancelled

      case TKError.Code.tokenNotFound.rawValue, TKError.Code.objectNotFound.rawValue:
        return .fallbackToApp

      default:
        return .nativeFatal
      }
    }
    return .nativeFatal
  }
}
