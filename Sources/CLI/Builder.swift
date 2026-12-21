import Foundation

enum Builder {
    static func build(bundleId: String, port: Int, outDir: URL) throws -> URL {
        let arch = try runChecked("/usr/bin/uname", ["-m"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let target = "\(arch)-apple-ios17.0-simulator"
        let platformPath = try runChecked("/usr/bin/xcrun", ["--sdk", "iphonesimulator", "--show-sdk-platform-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let plat = "\(platformPath)/Developer"

        let fm = FileManager.default
        if fm.fileExists(atPath: outDir.path) {
            try fm.removeItem(at: outDir)
        }
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        precondition(!EmbeddedRunner.objcSource.isEmpty, "Embedded WDALite.m is empty")
        precondition(!EmbeddedRunner.routesSource.isEmpty, "Embedded routes.js is empty")
        let objcURL = outDir.appendingPathComponent("WDALite.m")
        try EmbeddedRunner.objcSource.write(to: objcURL, atomically: true, encoding: .utf8)

        let appURL = outDir.appendingPathComponent("WDALite-Runner.app")
        let xctURL = appURL.appendingPathComponent("PlugIns/WDALite.xctest")
        try fm.copyItem(
            at: URL(fileURLWithPath: "\(plat)/Library/Xcode/Agents/XCTRunner.app"),
            to: appURL
        )
        try fm.createDirectory(at: xctURL, withIntermediateDirectories: true)

        let appPlist = appURL.appendingPathComponent("Info.plist").path
        _ = try runChecked("/usr/libexec/PlistBuddy", [
            "-c", "Set :CFBundleIdentifier \(bundleId)",
            "-c", "Set :CFBundleExecutable XCTRunner",
            "-c", "Set :CFBundleName WDALite-Runner",
            "-c", "Add :CFBundleDisplayName string Use \u{F8FF}",
            appPlist,
        ])

        // The template is fat (arm64 + arm64e); an arm64e host process cannot load the arm64 test bundle.
        let xctRunnerBin = appURL.appendingPathComponent("XCTRunner").path
        _ = try runChecked("/usr/bin/lipo", [xctRunnerBin, "-thin", arch, "-output", xctRunnerBin])

        _ = try runChecked("/usr/bin/xcrun", [
            "--sdk", "iphonesimulator", "clang",
            "-fobjc-arc", "-fmodules", "-bundle",
            "-target", target,
            "-F\(plat)/Library/Frameworks",
            "-F\(plat)/Library/PrivateFrameworks",
            "-framework", "XCTest",
            "-framework", "XCUIAutomation",
            "-framework", "JavaScriptCore",
            "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
            "-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../Frameworks",
            "-o", xctURL.appendingPathComponent("WDALite").path,
            objcURL.path,
        ])

        let xctPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>\(bundleId).xctest</string>
          <key>CFBundleExecutable</key><string>WDALite</string>
          <key>CFBundleName</key><string>WDALite</string>
          <key>CFBundlePackageType</key><string>BNDL</string>
          <key>CFBundleVersion</key><string>1</string>
          <key>CFBundleShortVersionString</key><string>1.0</string>
          <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
          <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
          <key>DTPlatformName</key><string>iphonesimulator</string>
          <key>MinimumOSVersion</key><string>17.0</string>
          <key>XCTContainsUITests</key><true/>
        </dict></plist>
        """
        try xctPlist.write(to: xctURL.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)

        _ = try runChecked("/bin/chmod", ["-R", "u+rwX,go+rX", appURL.path])
        _ = try runChecked("/usr/bin/codesign", ["-f", "-s", "-", xctURL.path])
        _ = try runChecked("/usr/bin/codesign", ["-f", "-s", "-", appURL.path])

        // xcodebuild cannot parse 5-digit runtime builds such as 24A94232 and then never injects the test frameworks.
        let xctestrunURL = outDir.appendingPathComponent("WDALite.xctestrun")
        let xctestrun = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>WDALite</key><dict>
            <key>TestHostPath</key><string>__TESTROOT__/WDALite-Runner.app</string>
            <key>TestHostBundleIdentifier</key><string>\(bundleId)</string>
            <key>TestBundlePath</key><string>__TESTHOST__/PlugIns/WDALite.xctest</string>
            <key>IsUITestBundle</key><true/>
            <key>IsXCTRunnerHostedTestBundle</key><true/>
            <key>UseUITargetAppProvidedByTests</key><true/>
            <key>TestingEnvironmentVariables</key><dict>
              <key>WDA_PORT</key><string>\(port)</string>
            </dict>
            <key>EnvironmentVariables</key><dict>
              <key>DYLD_FRAMEWORK_PATH</key><string>\(plat)/Library/Frameworks:\(plat)/Library/PrivateFrameworks</string>
              <key>DYLD_LIBRARY_PATH</key><string>\(plat)/usr/lib</string>
            </dict>
          </dict>
        </dict></plist>
        """
        try xctestrun.write(to: xctestrunURL, atomically: true, encoding: .utf8)
        return xctestrunURL
    }
}
