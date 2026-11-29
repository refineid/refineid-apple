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

  private static let maxUnderlyingErrorDepth = 8

  /// Classifies a full `NSError` chain with explicit security precedence.
  ///
  /// Walks `NSUnderlyingErrorKey` and `NSMultipleUnderlyingErrorsKey` up to
  /// `maxUnderlyingErrorDepth`:
  ///
  /// 1. Explicit authentication/PIN refusal (`errSecAuthFailed`,
  ///    `TKError.authenticationFailed`, `LAError.authenticationFailed`) always
  ///    wins as `.nativeFatal`.
  /// 2. Explicit user cancellation survives generic Security wrappers as
  ///    `.userCancelled`.
  /// 3. Recoverable missing/non-interactive/unavailable errors map to
  ///    `.fallbackToApp`.
  /// 4. Everything else fails closed as `.nativeFatal`.
  public static func classify(_ error: NSError) -> Self {
    let chain = Self.collectErrorChain(from: error)
    if chain.contains(where: Self.isExplicitAuthenticationRefusal) {
      return .nativeFatal
    }
    if chain.contains(where: Self.isExplicitCancellation) {
      return .userCancelled
    }
    if chain.contains(where: Self.isRecoverableFallback) {
      return .fallbackToApp
    }
    return .nativeFatal
  }

  /// Classifies a single Security, CryptoTokenKit, or LocalAuthentication error
  /// pair `(domain, code)`.
  public static func classify(domain: String, code: Int) -> Self {
    let pair = (domain, code)
    if Self.isExplicitAuthenticationRefusal(pair) {
      return .nativeFatal
    }
    if Self.isExplicitCancellation(pair) {
      return .userCancelled
    }
    if Self.isRecoverableFallback(pair) {
      return .fallbackToApp
    }
    return .nativeFatal
  }

  private static func collectErrorChain(from root: NSError) -> [(String, Int)] {
    var result: [(String, Int)] = []
    var queue: [(NSError, Int)] = [(root, 0)]
    while !queue.isEmpty {
      let (current, depth) = queue.removeFirst()
      result.append((current.domain, current.code))
      guard depth < Self.maxUnderlyingErrorDepth else { continue }
      if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
        queue.append((underlying, depth + 1))
      }
      if let multiple = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
        for child in multiple {
          queue.append((child, depth + 1))
        }
      }
    }
    return result
  }

  private static func isExplicitAuthenticationRefusal(_ pair: (String, Int)) -> Bool {
    if pair.0 == NSOSStatusErrorDomain {
      return OSStatus(pair.1) == errSecAuthFailed
    }
    if pair.0 == TKError.errorDomain {
      return pair.1 == TKError.Code.authenticationFailed.rawValue
    }
    if pair.0 == LAError.errorDomain {
      return pair.1 == LAError.authenticationFailed.rawValue
    }
    return false
  }

  private static func isExplicitCancellation(_ pair: (String, Int)) -> Bool {
    if pair.0 == NSOSStatusErrorDomain {
      return OSStatus(pair.1) == errSecUserCanceled
    }
    if pair.0 == TKError.errorDomain {
      return pair.1 == TKError.Code.canceledByUser.rawValue
    }
    if pair.0 == LAError.errorDomain {
      return pair.1 == LAError.userCancel.rawValue
        || pair.1 == LAError.systemCancel.rawValue
        || pair.1 == LAError.appCancel.rawValue
    }
    return false
  }

  private static func isRecoverableFallback(_ pair: (String, Int)) -> Bool {
    if pair.0 == NSOSStatusErrorDomain {
      switch OSStatus(pair.1) {
      case errSecItemNotFound, errSecInteractionNotAllowed, errSecUnimplemented,
        errSecMissingEntitlement, errSecNotAvailable:
        return true

      default:
        return false
      }
    }
    if pair.0 == TKError.errorDomain {
      return pair.1 == TKError.Code.tokenNotFound.rawValue
        || pair.1 == TKError.Code.objectNotFound.rawValue
        || pair.1 == TKError.Code.notImplemented.rawValue
    }
    if pair.0 == LAError.errorDomain {
      return pair.1 == LAError.notInteractive.rawValue
    }
    return false
  }
}
