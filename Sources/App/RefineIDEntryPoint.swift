// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import SwiftUI

  @main
  internal enum RefineIDEntryPoint {
    @MainActor
    internal static func main() {
      switch WebEidNativeInvocation(arguments: CommandLine.arguments) {
      case .application:
        RefineIDApp.main()
      case .host(let browser):
        WebEidNativeHost.run(browser: browser)
      case .unrecognizedExtension:
        #if DEBUG
          DevErrorLog.report("Browser Web eID refused an unrecognized add-on", source: .app)
        #endif
      }
    }
  }

#endif
