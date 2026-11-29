// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(macOS)

  import CardCore

  /// Forwarding label and error helpers for ``WebEidCoordinator``.
  extension WebEidCoordinator {
    internal static var cancelledError: WebEidError { WebEidLabels.cancelledError }
    internal static var timeoutError: WebEidError { WebEidLabels.timeoutError }

    internal static func originText(for command: WebEidCommand) -> String {
      WebEidLabels.originText(for: command)
    }

    internal static func requiredRole(for command: WebEidCommand) -> CredentialRole? {
      WebEidLabels.requiredRole(for: command)
    }

    internal static func dialogTitle(for command: WebEidCommand) -> String {
      WebEidLabels.dialogTitle(for: command)
    }

    internal static func pinPromptTitle(
      for role: CredentialRole,
      numbering: CredentialReferenceSet
    ) -> String {
      WebEidLabels.pinPromptTitle(for: role, numbering: numbering)
    }

    internal static func pinFieldPlaceholder(
      for role: CredentialRole,
      numbering: CredentialReferenceSet
    ) -> String {
      WebEidLabels.pinFieldPlaceholder(for: role, numbering: numbering)
    }

    internal static func confirmTitle(for command: WebEidCommand) -> String {
      WebEidLabels.confirmTitle(for: command)
    }
  }

#endif
