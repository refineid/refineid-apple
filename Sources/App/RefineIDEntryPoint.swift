// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.
// https://www.apache.org/licenses/LICENSE-2.0

#if os(macOS)

  import SwiftUI

  @main
  internal enum RefineIDEntryPoint {
    @MainActor
    internal static func main() {
      if FirefoxWebEidHost.isNativeInvocation(CommandLine.arguments) {
        FirefoxWebEidHost.run(arguments: CommandLine.arguments)
        return
      }
      RefineIDApp.main()
    }
  }

#endif
