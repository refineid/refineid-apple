// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import CryptoTokenKit
import Foundation
import LocalAuthentication
import Security

/// Maps `SecKeyCreateSignature` / CryptoTokenKit / LocalAuthentication failures
/// into Web eID dispositions.
public enum WebEidTokenErrorDisposition: Equatable, Sendable {
  case fallbackToApp
  case nativeFatal
  case userCancelled

  /// Classifies a Security, CryptoTokenKit, or LocalAuthentication error pair
  /// `(domain, code)`.
  ///
  /// Only explicit cancellation codes map to `.userCancelled`. Authentication
  /// failures (`errSecAuthFailed`, `TKError.authenticationFailed`,
  /// `LAError.authenticationFailed`) remain `.nativeFatal` so wrong or blocked
  /// PIN refusals are never disguised as user cancellation. Missing tokens and
  /// disallowed/non-interactive/unimplemented CTK UI fall back cleanly to the
  /// containing RefineID app.
  public static func classify(domain: String, code: Int) -> Self {
    if domain == NSOSStatusErrorDomain {
      return classifySecurityStatus(OSStatus(code))
    }
    if domain == TKError.errorDomain {
      return classifyTokenKitCode(code)
    }
    if domain == LAError.errorDomain {
      return classifyLocalAuthenticationCode(code)
    }
    return .nativeFatal
  }

  private static func classifySecurityStatus(_ status: OSStatus) -> Self {
    switch status {
    case errSecUserCanceled:
      .userCancelled

    case errSecItemNotFound, errSecInteractionNotAllowed, errSecUnimplemented,
      errSecMissingEntitlement, errSecNotAvailable:
      .fallbackToApp

    default:
      .nativeFatal
    }
  }

  private static func classifyTokenKitCode(_ code: Int) -> Self {
    switch code {
    case TKError.Code.canceledByUser.rawValue:
      .userCancelled

    case TKError.Code.tokenNotFound.rawValue,
      TKError.Code.objectNotFound.rawValue,
      TKError.Code.notImplemented.rawValue:
      .fallbackToApp

    default:
      .nativeFatal
    }
  }

  private static func classifyLocalAuthenticationCode(_ code: Int) -> Self {
    switch code {
    case LAError.userCancel.rawValue,
      LAError.systemCancel.rawValue,
      LAError.appCancel.rawValue:
      .userCancelled

    case LAError.notInteractive.rawValue:
      .fallbackToApp

    default:
      .nativeFatal
    }
  }
}
