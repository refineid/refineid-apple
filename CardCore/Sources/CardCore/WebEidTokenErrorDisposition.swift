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
  ///
  /// Only explicit cancellation codes map to `.userCancelled`. Authentication
  /// failures (`errSecAuthFailed`, `TKError.authenticationFailed`) remain
  /// `.nativeFatal` so wrong or blocked PIN refusals are never disguised as
  /// user cancellation. Missing tokens and disallowed/unimplemented CTK UI
  /// fall back cleanly to the containing RefineID app.
  public static func classify(domain: String, code: Int) -> Self {
    if domain == NSOSStatusErrorDomain {
      switch OSStatus(code) {
      case errSecUserCanceled:
        return .userCancelled

      case errSecItemNotFound, errSecInteractionNotAllowed, errSecUnimplemented:
        return .fallbackToApp

      default:
        return .nativeFatal
      }
    }
    if domain == TKError.errorDomain {
      switch code {
      case TKError.Code.canceledByUser.rawValue:
        return .userCancelled

      case TKError.Code.tokenNotFound.rawValue,
        TKError.Code.objectNotFound.rawValue,
        TKError.Code.notImplemented.rawValue:
        return .fallbackToApp

      default:
        return .nativeFatal
      }
    }
    return .nativeFatal
  }
}
