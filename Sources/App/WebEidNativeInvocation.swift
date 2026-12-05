// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import Foundation

  /// Classifies the launch arguments supplied by the registered browsers.
  internal enum WebEidNativeInvocation: Equatable {
    case application
    case host(Browser)
    case unrecognizedExtension

    internal enum Browser: Equatable {
      case chrome
      case firefox

      /// Developer ID identities of the stable browsers that launch the host.
      internal var requirement: String {
        switch self {
        case .firefox:
          #"anchor apple generic and identifier "org.mozilla.firefox" and certificate leaf[subject.OU] = "43AQ936H96""#
        case .chrome:
          #"anchor apple generic and identifier "com.google.Chrome" and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        }
      }
    }

    private static let manifestName = "eu.webeid.json"
    private static let firefoxExtension = "{e68418bc-f2b0-4459-a9ea-3e72b6751b07}"
    private static let chromeExtensionScheme = "chrome-extension://"
    private static let chromeOrigin = chromeExtensionScheme + "ncibgoaomkmdpilpocfeponihegamlic/"
    private static let browserArgumentIndex = 1
    private static let firefoxExtensionIndex = 2

    internal init(arguments: [String]) {
      guard arguments.indices.contains(Self.browserArgumentIndex) else {
        self = .application
        return
      }
      let caller = arguments[Self.browserArgumentIndex]
      // Chrome passes the caller's origin on macOS. Firefox passes the
      // manifest path and the add-on ID as separate arguments.
      if caller.hasPrefix(Self.chromeExtensionScheme) {
        self = caller == Self.chromeOrigin ? .host(.chrome) : .unrecognizedExtension
      } else if URL(fileURLWithPath: caller).lastPathComponent == Self.manifestName {
        let addon =
          arguments.indices.contains(Self.firefoxExtensionIndex)
          ? arguments[Self.firefoxExtensionIndex] : nil
        self = addon == Self.firefoxExtension ? .host(.firefox) : .unrecognizedExtension
      } else {
        self = .application
      }
    }
  }

#endif
