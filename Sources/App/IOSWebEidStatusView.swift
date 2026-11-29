// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

#if os(iOS)

  import SwiftUI

  /// Terminal completion or blocking-notice view shown inside ``IOSWebEidSheetView``.
  internal struct IOSWebEidStatusView: View {
    // MARK: Nested Types

    private enum Layout {
      static let iconSize: CGFloat = 48
      static let spacing: CGFloat = 14
      static let padding: CGFloat = 24
    }

    // MARK: Properties

    internal let symbol: String
    internal let tint: Color
    internal let heading: String
    internal let origin: String
    internal let detail: String
    internal let buttonTitle: String
    internal let onDone: () -> Void

    // MARK: Computed Properties

    internal var body: some View {
      VStack(spacing: Layout.spacing) {
        Spacer()
        Image(systemName: symbol)
          .font(.system(size: Layout.iconSize))
          .foregroundStyle(tint)
          .accessibilityHidden(true)
        Text(heading)
          .font(.title3.weight(.semibold))
          .multilineTextAlignment(.center)
        Text(origin)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        Text(detail)
          .font(.body)
          .multilineTextAlignment(.center)
        Button(buttonTitle, action: onDone)
          .buttonStyle(.borderedProminent)
          .accessibilityIdentifier("webEidDone")
        Spacer()
      }
      .padding(Layout.padding)
    }
  }

#endif
