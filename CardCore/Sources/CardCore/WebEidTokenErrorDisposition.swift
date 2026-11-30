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

  private struct ErrorChainTraversal {
    let pairs: [(String, Int)]
    let truncated: Bool
  }

  private static let maxUnderlyingErrorDepth = 8
  private static let maxVisitedErrorNodes = 64

  /// Classifies a full `NSError` chain with explicit security precedence.
  ///
  /// Walks `NSUnderlyingErrorKey` and `NSMultipleUnderlyingErrorsKey` up to
  /// `maxUnderlyingErrorDepth` and `maxVisitedErrorNodes`:
  /// 1. Explicit authentication/PIN refusal (`errSecAuthFailed`,
  ///    `TKError.authenticationFailed`, `LAError.authenticationFailed`) and
  ///    explicit cryptographic/SM integrity failures (`TKError.corruptedData`)
  ///    always win as `.nativeFatal`.
  /// 2. Truncated chains fail closed as `.nativeFatal` so an unvisited fatal
  ///    error cannot be downgraded to app handoff.
  /// 3. Explicit user cancellation survives generic Security wrappers as
  ///    `.userCancelled`.
  /// 4. Recoverable missing/non-interactive/unavailable errors map to
  ///    `.fallbackToApp`.
  /// 5. Everything else fails closed as `.nativeFatal`.
  public static func classify(_ error: NSError) -> Self {
    let traversal = Self.collectErrorChain(from: error)
    if traversal.pairs.contains(where: Self.isExplicitFatal) {
      return .nativeFatal
    }
    if traversal.truncated {
      return .nativeFatal
    }
    if traversal.pairs.contains(where: Self.isExplicitCancellation) {
      return .userCancelled
    }
    if traversal.pairs.contains(where: Self.isRecoverableFallback) {
      return .fallbackToApp
    }
    return .nativeFatal
  }

  /// Classifies a single Security, CryptoTokenKit, or LocalAuthentication error
  /// pair `(domain, code)`.
  public static func classify(domain: String, code: Int) -> Self {
    let pair = (domain, code)
    if Self.isExplicitFatal(pair) {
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

  private static func collectErrorChain(from root: NSError) -> ErrorChainTraversal {
    var result: [(String, Int)] = []
    var queue: [(NSError, Int)] = [(root, 0)]
    var cursor = 0
    var truncated = false
    while cursor < queue.count {
      guard result.count < Self.maxVisitedErrorNodes else {
        truncated = true
        break
      }
      let (current, depth) = queue[cursor]
      cursor += 1
      result.append((current.domain, current.code))
      let children = Self.underlyingChildren(of: current)
      guard !children.isEmpty else { continue }
      guard depth < Self.maxUnderlyingErrorDepth else {
        truncated = true
        continue
      }
      for child in children {
        queue.append((child, depth + 1))
      }
    }
    return ErrorChainTraversal(pairs: result, truncated: truncated)
  }

  private static func underlyingChildren(of error: NSError) -> [NSError] {
    var children: [NSError] = []
    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
      children.append(underlying)
    }
    if let multiple = error.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
      children.append(contentsOf: multiple)
    }
    return children
  }

  private static func isExplicitFatal(_ pair: (String, Int)) -> Bool {
    if pair.0 == NSOSStatusErrorDomain {
      guard let status = OSStatus(exactly: pair.1) else { return false }
      return status == errSecAuthFailed
    }
    if pair.0 == TKError.errorDomain {
      return pair.1 == TKError.Code.authenticationFailed.rawValue
        || pair.1 == TKError.Code.corruptedData.rawValue
    }
    if pair.0 == LAError.errorDomain {
      return pair.1 == LAError.authenticationFailed.rawValue
    }
    return false
  }

  private static func isExplicitCancellation(_ pair: (String, Int)) -> Bool {
    if pair.0 == NSOSStatusErrorDomain {
      guard let status = OSStatus(exactly: pair.1) else { return false }
      return status == errSecUserCanceled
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
      guard let status = OSStatus(exactly: pair.1) else { return false }
      switch status {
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
