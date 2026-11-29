// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

/// Persisted cancellation markers and sender bindings for the two-phase iOS
/// Safari Web eID handoff.
extension WebEidBridgeStore {
  #if DEBUG
    private static let debugTraceFilename = "debug-trace.log"
    private static let debugTraceMaximumBytes = 4_096
  #endif

  /// Writes an atomic `0600` cancellation marker so the containing app aborts
  /// an already-claimed ceremony before touching the card.
  @discardableResult
  public func writeCancellation(nonce: UUID) -> Bool {
    guard let folder = ensureDirectory() else { return false }
    let fileURL = folder.appendingPathComponent(nonce.uuidString + Self.cancelSuffix)
    let tempURL = folder.appendingPathComponent(Self.tempPrefix + UUID().uuidString)
    guard Self.writeSecureFile(Data(), to: tempURL) else { return false }
    guard Darwin.rename(tempURL.path, fileURL.path) == 0 else {
      _ = Darwin.unlink(tempURL.path)
      return false
    }
    return true
  }

  /// Returns whether Safari has recorded a cancellation marker for `nonce`.
  public func isCancelled(nonce: UUID) -> Bool {
    guard let directory else { return false }
    let fileURL = directory.appendingPathComponent(nonce.uuidString + Self.cancelSuffix)
    let descriptor = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW)
    guard descriptor >= 0 else { return false }
    Darwin.close(descriptor)
    return true
  }

  /// Removes a cancellation marker once the app has observed it.
  public func removeCancellation(nonce: UUID) {
    guard let directory else { return }
    let fileURL = directory.appendingPathComponent(nonce.uuidString + Self.cancelSuffix)
    _ = Darwin.unlink(fileURL.path)
  }

  /// Writes an atomic `0600` sender binding so iOS poll and cancel operations
  /// remain bound to their initiating origin and tab across background restarts.
  @discardableResult
  public func writeHandoffBinding(_ binding: WebEidHandoffBinding) -> Bool {
    guard let folder = ensureDirectory() else { return false }
    let fileURL = folder.appendingPathComponent(binding.nonce.uuidString + Self.handoffSuffix)
    return writeAtomically(binding, to: fileURL, in: folder)
  }

  /// Reads the sender binding for `nonce` without consuming it.
  public func readHandoffBinding(nonce: UUID) -> WebEidHandoffBinding? {
    guard let directory else { return nil }
    let fileURL = directory.appendingPathComponent(nonce.uuidString + Self.handoffSuffix)
    guard
      let data = Self.readRegularFileNoFollow(at: fileURL),
      let binding = try? JSONDecoder().decode(WebEidHandoffBinding.self, from: data),
      binding.nonce == nonce
    else {
      return nil
    }
    return binding
  }

  /// Removes the persisted sender binding once the handoff terminates.
  public func removeHandoffBinding(nonce: UUID) {
    guard let directory else { return }
    let fileURL = directory.appendingPathComponent(nonce.uuidString + Self.handoffSuffix)
    _ = Darwin.unlink(fileURL.path)
  }

  #if DEBUG
    /// Appends one sanitized protocol-lifecycle line (`#if DEBUG` only) to a
    /// bounded `0600` `O_NOFOLLOW` log inside the bridge directory.
    ///
    /// Callers must pass only static command/outcome tokens; never pass origins,
    /// nonces, challenges, certificates, hashes, or cardholder data.
    public func appendDebugTrace(_ event: String) {
      guard let folder = ensureDirectory() else { return }
      let fileURL = folder.appendingPathComponent(Self.debugTraceFilename)
      let timestamp = ISO8601DateFormatter().string(from: Date())
      let sanitized = event.replacingOccurrences(of: "\n", with: " ")
      let entry = Data("\(timestamp) \(sanitized)\n".utf8)
      var combined = Self.readRegularFileNoFollow(at: fileURL) ?? Data()
      combined.append(entry)
      if combined.count > Self.debugTraceMaximumBytes {
        let excess = combined.count - Self.debugTraceMaximumBytes
        let trimmed = combined.dropFirst(excess)
        if let newlineIndex = trimmed.firstIndex(of: UInt8(ascii: "\n")) {
          combined = Data(trimmed[trimmed.index(after: newlineIndex)...])
        } else {
          combined = Data(trimmed)
        }
      }
      let tempURL = folder.appendingPathComponent(Self.tempPrefix + UUID().uuidString)
      guard Self.writeSecureFile(combined, to: tempURL) else { return }
      if Darwin.rename(tempURL.path, fileURL.path) != 0 {
        _ = Darwin.unlink(tempURL.path)
      }
    }

    /// Reads the sanitized `#if DEBUG` bridge trace lines, or empty when absent.
    public func readDebugTrace() -> [String] {
      guard let directory else { return [] }
      let fileURL = directory.appendingPathComponent(Self.debugTraceFilename)
      guard
        let data = Self.readRegularFileNoFollow(at: fileURL),
        let text = String(data: data, encoding: .utf8)
      else {
        return []
      }
      return text.split(whereSeparator: \.isNewline).map(String.init)
    }
  #endif
}
